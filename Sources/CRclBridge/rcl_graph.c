//
// rcl_graph.c
// The publishers, subscriptions and service servers of the ROS graph as rcl sees them,
// for ROS2Context.topicGraph() and ROS2Context.graph().
//

#include "rcl_bridge.h"

#include <rcl/error_handling.h>
#include <rcl/graph.h>
#include <rcutils/allocator.h>
#include <rcutils/types/string_array.h>
#include <rmw/names_and_types.h>
#include <rmw/topic_endpoint_info_array.h>
#include <rmw/types.h>
#include <rosidl_runtime_c/type_hash.h>

#include "crcl_internal.h"
#include "signal_mask_scope.h"

#include <stdbool.h>
#include <stddef.h>
#include <string.h>

// The CRCL_RMW_* values in rcl_bridge.h are what Swift compares the reported
// QoS against. They must stay rmw's own enum values.
_Static_assert(
    CRCL_RMW_RELIABILITY_SYSTEM_DEFAULT == RMW_QOS_POLICY_RELIABILITY_SYSTEM_DEFAULT,
    "CRCL_RMW_RELIABILITY_SYSTEM_DEFAULT drifted from rmw");
_Static_assert(
    CRCL_RMW_RELIABILITY_RELIABLE == RMW_QOS_POLICY_RELIABILITY_RELIABLE,
    "CRCL_RMW_RELIABILITY_RELIABLE drifted from rmw");
_Static_assert(
    CRCL_RMW_RELIABILITY_BEST_EFFORT == RMW_QOS_POLICY_RELIABILITY_BEST_EFFORT,
    "CRCL_RMW_RELIABILITY_BEST_EFFORT drifted from rmw");
_Static_assert(
    CRCL_RMW_RELIABILITY_UNKNOWN == RMW_QOS_POLICY_RELIABILITY_UNKNOWN,
    "CRCL_RMW_RELIABILITY_UNKNOWN drifted from rmw");
_Static_assert(
    CRCL_RMW_RELIABILITY_BEST_AVAILABLE == RMW_QOS_POLICY_RELIABILITY_BEST_AVAILABLE,
    "CRCL_RMW_RELIABILITY_BEST_AVAILABLE drifted from rmw");
_Static_assert(
    CRCL_RMW_DURABILITY_SYSTEM_DEFAULT == RMW_QOS_POLICY_DURABILITY_SYSTEM_DEFAULT,
    "CRCL_RMW_DURABILITY_SYSTEM_DEFAULT drifted from rmw");
_Static_assert(
    CRCL_RMW_DURABILITY_TRANSIENT_LOCAL == RMW_QOS_POLICY_DURABILITY_TRANSIENT_LOCAL,
    "CRCL_RMW_DURABILITY_TRANSIENT_LOCAL drifted from rmw");
_Static_assert(
    CRCL_RMW_DURABILITY_VOLATILE == RMW_QOS_POLICY_DURABILITY_VOLATILE,
    "CRCL_RMW_DURABILITY_VOLATILE drifted from rmw");
_Static_assert(
    CRCL_RMW_DURABILITY_UNKNOWN == RMW_QOS_POLICY_DURABILITY_UNKNOWN,
    "CRCL_RMW_DURABILITY_UNKNOWN drifted from rmw");
_Static_assert(
    CRCL_RMW_DURABILITY_BEST_AVAILABLE == RMW_QOS_POLICY_DURABILITY_BEST_AVAILABLE,
    "CRCL_RMW_DURABILITY_BEST_AVAILABLE drifted from rmw");

static const char *or_empty(const char *s) { return s ? s : ""; }

#define TYPE_HASH_PREFIX "RIHS01_"
#define TYPE_HASH_BUFFER_SIZE (sizeof(TYPE_HASH_PREFIX) + 2 * ROSIDL_TYPE_HASH_SIZE)

/// `hash` as text in `buffer`, or NULL for the zero hash of an endpoint without one.
static const char *type_hash_text(const rosidl_type_hash_t *hash, char buffer[TYPE_HASH_BUFFER_SIZE]) {
    static const char digits[] = "0123456789abcdef";
    if (hash->version != 1) return NULL;
    memcpy(buffer, TYPE_HASH_PREFIX, sizeof(TYPE_HASH_PREFIX));
    char *out = buffer + sizeof(TYPE_HASH_PREFIX) - 1;
    for (size_t i = 0; i < ROSIDL_TYPE_HASH_SIZE; ++i) {
        *out++ = digits[hash->value[i] >> 4];
        *out++ = digits[hash->value[i] & 0x0f];
    }
    *out = '\0';
    return buffer;
}

/// rcl_get_publishers_info_by_topic or rcl_get_subscriptions_info_by_topic.
typedef rcl_ret_t (*endpoints_by_topic_t)(
    const rcl_node_t *node, rcutils_allocator_t *allocator, const char *topic_name, bool no_mangle,
    rcl_topic_endpoint_info_array_t *endpoints);

static int graph_endpoints(
    crcl_node_t *n, endpoints_by_topic_t endpoints_by_topic, crcl_graph_endpoint_callback_t cb, void *ctx) {
    rcl_allocator_t alloc = rcl_get_default_allocator();
    rcl_names_and_types_t topics = rcl_get_zero_initialized_names_and_types();
    // no_demangle == false: rmw strips the DDS `rt/` prefix, turns DDS type
    // names into ROS ones and leaves out the service request / reply topics.
    rcl_ret_t ret = rcl_get_topic_names_and_types(&n->node, &alloc, false, &topics);
    if (ret != RCL_RET_OK) {
        crcl__capture_rcl_error();
        // Keep the captured message: a failing fini must not leave a second
        // error behind for the next capture.
        if (rcl_names_and_types_fini(&topics) != RCL_RET_OK) rcl_reset_error();
        return (int)ret;
    }
    int result = 0;
    for (size_t i = 0; i < topics.names.size; ++i) {
        const char *topic = topics.names.data[i];
        if (!topic) continue;
        rcl_topic_endpoint_info_array_t endpoints = rcl_get_zero_initialized_topic_endpoint_info_array();
        // no_mangle == false: `topic` is a ROS name, rmw mangles it itself.
        ret = endpoints_by_topic(&n->node, &alloc, topic, false, &endpoints);
        if (ret != RCL_RET_OK) {
            crcl__capture_rcl_error();
            if (rcl_topic_endpoint_info_array_fini(&endpoints, &alloc) != RMW_RET_OK) rcl_reset_error();
            result = (int)ret;
            break;
        }
        // A name without an endpoint of this kind yields no callback. Each
        // endpoint carries its own type, so a name with two types reports both.
        for (size_t j = 0; j < endpoints.size; ++j) {
            const rmw_topic_endpoint_info_t *e = &endpoints.info_array[j];
            char type_hash[TYPE_HASH_BUFFER_SIZE];
            cb(ctx, topic, or_empty(e->topic_type), (int)e->qos_profile.reliability,
               (int)e->qos_profile.durability, or_empty(e->node_name), or_empty(e->node_namespace),
               type_hash_text(&e->topic_type_hash, type_hash));
        }
        if (rcl_topic_endpoint_info_array_fini(&endpoints, &alloc) != RMW_RET_OK) rcl_reset_error();
    }
    if (rcl_names_and_types_fini(&topics) != RCL_RET_OK) rcl_reset_error();
    return result;
}

// The graph calls only read rmw's local graph cache. They run in the signal
// mask scope anyway, like crcl_context_create, so that a CycloneDDS thread
// started on this path cannot change the process's signal masks (#290, see
// Sources/CSignalMask/signal_mask_scope.c).
static int masked_graph_endpoints(
    crcl_node_t *n, endpoints_by_topic_t endpoints_by_topic, crcl_graph_endpoint_callback_t cb, void *ctx) {
    if (!n || !cb) {
        crcl__set_error("rcl graph: NULL node or callback");
        return -1;
    }
    swiftros2_signal_mask_scope_t scope;
    swiftros2_signal_mask_scope_enter(&scope);
    int ret = graph_endpoints(n, endpoints_by_topic, cb, ctx);
    swiftros2_signal_mask_scope_exit(&scope);
    return ret;
}

int crcl_graph_publishers(crcl_node_t *n, crcl_graph_endpoint_callback_t cb, void *ctx) {
    return masked_graph_endpoints(n, rcl_get_publishers_info_by_topic, cb, ctx);
}

int crcl_graph_subscriptions(crcl_node_t *n, crcl_graph_endpoint_callback_t cb, void *ctx) {
    return masked_graph_endpoints(n, rcl_get_subscriptions_info_by_topic, cb, ctx);
}

/// Whether the node at `index` has the name and namespace of an earlier one.
static bool is_repeated_node(
    const rcutils_string_array_t *names, const rcutils_string_array_t *namespaces, size_t index) {
    for (size_t i = 0; i < index; ++i) {
        if (names->data[i] && namespaces->data[i] &&
            strcmp(names->data[i], names->data[index]) == 0 &&
            strcmp(namespaces->data[i], namespaces->data[index]) == 0) {
            return true;
        }
    }
    return false;
}

/// Reports the services of one node. Returns 0 also when the node has left.
static int graph_services_of_node(
    crcl_node_t *n, const char *name, const char *namespace_,
    crcl_graph_service_server_callback_t cb, void *ctx) {
    rcl_allocator_t alloc = rcl_get_default_allocator();
    rcl_names_and_types_t services = rcl_get_zero_initialized_names_and_types();
    rcl_ret_t ret =
        rcl_get_service_names_and_types_by_node(&n->node, &alloc, name, namespace_, &services);
    if (ret == RCL_RET_OK) {
        for (size_t i = 0; i < services.names.size; ++i) {
            const char *service = services.names.data[i];
            if (!service) continue;
            for (size_t j = 0; j < services.types[i].size; ++j) {
                cb(ctx, service, or_empty(services.types[i].data[j]), name, namespace_);
            }
        }
    } else if (ret == RCL_RET_NODE_NAME_NON_EXISTENT) {
        rcl_reset_error();
        ret = RCL_RET_OK;
    } else {
        crcl__capture_rcl_error();
    }
    if (rcl_names_and_types_fini(&services) != RCL_RET_OK) rcl_reset_error();
    return (int)ret;
}

static int graph_service_servers(
    crcl_node_t *n, crcl_graph_service_server_callback_t cb, void *ctx) {
    rcl_allocator_t alloc = rcl_get_default_allocator();
    rcutils_string_array_t names = rcutils_get_zero_initialized_string_array();
    rcutils_string_array_t namespaces = rcutils_get_zero_initialized_string_array();
    int result = (int)rcl_get_node_names(&n->node, alloc, &names, &namespaces);
    if (result != RCL_RET_OK) {
        crcl__capture_rcl_error();
    } else {
        for (size_t i = 0; i < names.size && result == 0; ++i) {
            if (!names.data[i] || !namespaces.data[i]) continue;
            if (is_repeated_node(&names, &namespaces, i)) continue;
            result = graph_services_of_node(n, names.data[i], namespaces.data[i], cb, ctx);
        }
    }
    if (rcutils_string_array_fini(&names) != RCUTILS_RET_OK) rcl_reset_error();
    if (rcutils_string_array_fini(&namespaces) != RCUTILS_RET_OK) rcl_reset_error();
    return result;
}

int crcl_graph_service_servers(
    crcl_node_t *n, crcl_graph_service_server_callback_t cb, void *ctx) {
    if (!n || !cb) {
        crcl__set_error("crcl_graph_service_servers: NULL node or callback");
        return -1;
    }
    swiftros2_signal_mask_scope_t scope;
    swiftros2_signal_mask_scope_enter(&scope);
    int ret = graph_service_servers(n, cb, ctx);
    swiftros2_signal_mask_scope_exit(&scope);
    return ret;
}
