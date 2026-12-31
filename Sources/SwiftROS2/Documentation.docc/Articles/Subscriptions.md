# Receiving Messages

Choose how a subscription delivers its messages, and attach its handler before the
first sample can arrive.

## Overview

A ``ROS2Subscription`` delivers in one of two ``SubscriptionDelivery`` modes:

- ``SubscriptionDelivery/stream`` delivers every message. It is what
  ``ROS2Node/createSubscription(_:topic:qos:)`` creates, unchanged from 3.0.
- ``SubscriptionDelivery/latestOnly`` delivers only the newest message, for large
  messages and slow handlers: camera images, point clouds, maps.

Four overloads create a subscription:

| Call | Delivery | Handler |
|---|---|---|
| ``ROS2Node/createSubscription(_:topic:qos:)`` | `.stream` | none; iterate ``ROS2Subscription/messages`` or call ``ROS2Subscription/onMessage(_:)`` |
| ``ROS2Node/createSubscription(_:topic:qos:delivery:)`` | the one you pass | none; call ``ROS2Subscription/onMessage(_:)`` |
| ``ROS2Node/createSubscription(_:topic:qos:delivery:handler:)`` | the one you pass | attached before the transport subscriber exists |
| ``ROS2Node/createSubscription(_:topic:qos:delivery:options:handler:)`` | the one you pass | the same, with ``SubscriptionOptions`` |

A call without `delivery:` resolves to the first overload, so 3.0 code keeps its
behavior. The newer overloads take `qos:` without a default.

A topic whose type the app has no Swift code for is read with a raw subscription; see
"Reading messages without their type" below.

## Stream delivery

Each message is decoded on the transport's receive thread (a zenoh-pico read task, a
CycloneDDS listener thread or an rcl wait thread), yielded into
``ROS2Subscription/messages``, then passed to the handler on the same thread:

```swift
let sub = try await node.createSubscription(Imu.self, topic: "imu")
for await imu in sub.messages {
    print(imu.linearAcceleration)
}
```

`messages` keeps the newest 100 messages whether or not anyone iterates it, so a
`.stream` subscription that only uses its handler still holds up to 100 decoded
messages. A slow handler holds the receive thread, and on wire Zenoh one thread
serves the whole session: it reads, runs the `.stream` handlers, sends the keep-alives
and delivers the replies and the timeouts of service and action calls. So keep a
`.stream` handler short there. While one runs, the session sends no keep-alive, and the
router drops a session from which it has heard nothing for 10 s. A keep-alive is due
every third of that time, and it is left out when anything else was sent since the last
one. So a handler that blocks for about 3 s can cost the session. A service or action
call on the same context gets neither its reply nor its timeout before the handler
returns.

## Latest-only delivery

```swift
let camera = try await node.createSubscription(
    Image.self, topic: "camera/image_raw", qos: .sensorData, delivery: .latestOnly
) { image in
    render(image)
}
```

The transport's receive thread stores the raw payload in a one-message slot, replacing
one that was not delivered yet, and returns. It never decodes, never calls your code
and never waits. A serial dispatch queue owned by the subscription takes the slot,
decodes it and calls the handler, until the slot is empty. So:

- a slow handler never blocks the transport, and the handler never runs concurrently
  with itself;
- each message the handler gets arrived after the previous one, and the newest one is
  always delivered;
- a payload replaced before it was delivered is never decoded, and at most one payload
  waits while one message is being handled;
- ``ROS2Subscription/messages`` is empty and already finished, so `for await` ends at
  once;
- the reader keeps history `keepLast(1)`, whatever the `qos` history says. History
  depth is not a matching policy, so this changes no match;
- ``ROS2Subscription/decodeFailureCount`` counts failures among the delivered payloads
  only.

Without a handler, payloads keep replacing the slot. ``ROS2Subscription/onMessage(_:)``
delivers the newest one as soon as it is set.

## Attaching the handler at creation

``ROS2Node/createSubscription(_:topic:qos:delivery:handler:)`` stores the handler before
the transport subscriber is created, so nothing that arrives during creation is missed.
That matters for transient-local topics (``QoSProfile/latched``), whose cached samples
can arrive before `createSubscription` returns:

```swift
let staticTransforms = try await node.createSubscription(
    TFMessage.self, topic: "/tf_static", qos: .latched, delivery: .stream
) { message in
    store(message.transforms)
}
```

How a late joiner gets the cached samples depends on the transport:

- **Wire Zenoh.** The subscription queries the caches of the topic's transient-local
  publishers once, when it is created, and delivers the replies before the live samples
  that arrived meanwhile. The query waits at most 5 s, or as long as you say (see
  below), and up to 1000 live samples are held while it runs. A publisher that appears later is not queried; its later publishes
  reach the subscription directly. A volatile publisher has no cache.
- **Wire DDS and RCL.** CycloneDDS and rmw replay the cached samples while the reader is
  created.

## Waiting longer for a large latched message

On wire Zenoh a cached message that arrives after the query has ended is dropped, and
nothing asks for it again. A point cloud map over Wi-Fi can take longer than 5 s. Pass
``SubscriptionOptions`` with a longer ``SubscriptionOptions/historyTimeout``:

```swift
let map = try await node.createSubscription(
    PointCloud2.self, topic: "map/pointcloud", qos: .latched, delivery: .latestOnly,
    options: SubscriptionOptions(historyTimeout: .seconds(30))
) { cloud in
    show(cloud)
}
```

The query ends as soon as every cache has answered, so a longer time costs nothing while
they do. When one never answers, the subscription delivers nothing, live samples
included, until the time is over: do not ask for more than the message needs. The option
has no effect on wire DDS and RCL, and none on a volatile subscription.

## Reading messages without their type

``ROS2Node/createRawSubscription(topic:typeName:typeHash:qos:options:handler:)`` needs the
name of a topic's type only. It delivers every message as a ``ROS2RawMessage``: the
serialized bytes with their CDR header, and the time they were received. Use it to
measure a topic, to record it, or to keep messages and decode the ones you need:

```swift
for topic in try await context.graph().topics where topic.name == "/scan" {
    let scan = try await node.createRawSubscription(
        topic: topic.name, typeName: topic.typeName
    ) { message in
        meter.add(bytes: message.size, at: message.receivedAt)
    }
}
```

- The handler runs on the transport's receive thread and must not block. There is no
  stream of messages and no ``SubscriptionDelivery/latestOnly`` mode: let the handler count,
  or hand over what you want to keep.
- ``ROS2RawMessage/decode(as:)`` decodes on the caller's thread, with the schema of the
  context's distribution. Nothing checks that the message is of the type you name.
- The topics beside services and actions are read the same way, by the names and types the
  graph has for them. What a service with introspection is asked and answers is on
  `/set_bool/_service_event`, a `std_srvs/srv/SetBool_Event`. The goals of an action are on
  `/fibonacci/_action/send_goal/_service_event`, and its feedback is on
  `/fibonacci/_action/feedback`, an `example_interfaces/action/Fibonacci_FeedbackMessage`.
- Without a type hash the subscription takes every version of the type. On wire Zenoh from
  Jazzy on, a message's key ends in the hash of its type, and a typed subscription gets
  only the messages with the hash it was compiled with. Pass `typeHash:` to do the same.
- On DDS a subscription that asks for more than a publisher offers (reliable delivery from
  a best-effort publisher, for example) gets nothing, silently. Take the QoS from the
  topic's ``TopicInfo/publishers``.
- On RCL, a type whose support is not in the build is read by a DDS reader below rcl, which
  `ros2 topic info` lists without its node. Over `rmw_zenoh_cpp` there is none, and the
  call throws ``TransportError/unsupportedFeature(_:)``.

## Cancelling

``ROS2Subscription/cancel()`` finishes `messages`, drops the handler and closes the
transport subscriber. It does not wait for a handler call in progress, with the
exception below. On a `.latestOnly` subscription it also drops the undelivered payload;
at most one handler call that had already passed its last check may still run after
`cancel()` returns, and no later call starts. Calling `cancel()` from inside a
`.latestOnly` handler is safe.

The exception is wire Zenoh. There `cancel()` from another thread waits until the
message that is being delivered on the topic has been handled: by this subscription's
`.stream` handler and by those of the context's other `.stream` subscriptions on the
same topic. So do not call it from a thread that one of those handlers is waiting for,
such as the main thread while a handler runs `DispatchQueue.main.sync`. The wait is no
promise that no handler is running when `cancel()` returns: the first messages of a
TRANSIENT_LOCAL subscription (the publishers' cached samples, see "Attaching the handler
at creation", and what arrived while they were fetched) are delivered another way, and
`cancel()` does not wait for that handler call. A `cancel()` on a subscription that is
already being cancelled returns at once. Called from inside a `.stream` handler of the
same context, it returns at once, and the cancelled subscription's handler is not called
again.

On RCL, calling it from inside a `.stream` handler stops delivery but leaks the rcl
subscription, because rcl cannot destroy it from the thread that runs the handler.
