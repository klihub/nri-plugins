# Restrict the log assertions to the cpuclass-related log lines.
plugin_log_filter='   *cpuclass   *'

OVERRIDE_SYS_CPUFREQ='[{"cpus": "0-15", "base": 2900000, "min": 800000, "max": 3800000}]'
OVERRIDE_SST='{"supported": true, "clos_count": 4, "packages": [{"id": 0, "cpus": "0-7", "tf_supported": true, "cp_supported": true, "max_hp_cpus": 2}, {"id": 1, "cpus": "8-15", "tf_supported": true, "cp_supported": true, "max_hp_cpus": 2}]}'
OVERRIDE_SST_STATE_DIR="/tmp/nri-pct-mock"

CPU_CLASSES="[
  { name: shared   , minFreq: min  , maxFreq: base , pctPriority: low },
  { name: reserved , minFreq: min  , maxFreq: turbo },
  { name: exclusive, minFreq: turbo, maxFreq: turbo, pctPriority: high, publishExtendedResource: true },
  { name: class1   , minFreq: min  , maxFreq: base },
  { name: class2   , minFreq: min  , maxFreq: base },
  { name: basebase , minFreq: base , maxFreq: base },
  { name: baseturbo, minFreq: base , maxFreq: turbo } ]"
DEFAULT_EXCLUSIVE_CPUCLASS="exclusive"
SHARED_CPUCLASS="shared"
RESERVED_CPUCLASS="reserved"
DEBUG_LOGGERS="agent cpu cpuclass"

cleanup-test --helm

helm_config=$(COLOCATE_PODS=false \
              DEBUG_LOGGERS="$DEBUG_LOGGERS" \
              CPU_CLASSES="$CPU_CLASSES" \
              SHARED_CPUCLASS="$SHARED_CPUCLASS" \
              RESERVED_CPUCLASS="$RESERVED_CPUCLASS" \
              DEFAULT_EXCLUSIVE_CPUCLASS="$DEFAULT_EXCLUSIVE_CPUCLASS" \
              EXTRA_ENV_OVERRIDE_SYS_CPUFREQ="$OVERRIDE_SYS_CPUFREQ" \
              EXTRA_ENV_OVERRIDE_SST="$OVERRIDE_SST" \
              EXTRA_ENV_OVERRIDE_SST_STATE_DIR="$OVERRIDE_SST_STATE_DIR" \
    instantiate helm-config.yaml) helm-launch topology-aware

# Verify cpuclass-related initialization during startup.
wait-assert-log-contains 'PrepareManagedMode done' "managed mode startup missing"
wait-assert-log-contains 'ConfigureClos.*ClosID:0 MinFreq:3800000 MaxFreq:3800000' "HP CLOS 0 not programmed with MinFreq=MaxFreq=turbo (3800000)"
wait-assert-log-contains 'ConfigureClos.*ClosID:3 MinFreq:800000 MaxFreq:2900000' "LP CLOS 3 not programmed with MinFreq=min (800000) MaxFreq=base (2900000)"
wait-assert-log-contains 'EnableCP done' "EnableCP missing"
wait-node-resource cpuclass.resource-policy.nri.io/exclusive 4 \
    "expected 4 PCT HP CPUs published as extended resources"

#
# Reserved pool CPU class assignment
#

cpu0=0
assert-cpu-freq $cpu0 reserved

#
# Default exclusive CPU class assignment
#

# Create pod with 4 containers eligible for exclusive CPU allocation.
# Verify that each exclusive CPU gets assigned to the default CPU class
# which is configured with high PCT priority.
CONTCOUNT=4 CPU=1 create guaranteed

pod=pod0
cpu0=$(container-cpus $pod ${pod}c0)
assert-cpu-clos $cpu0 "CLOS 0"
cpu1=$(container-cpus $pod ${pod}c1)
assert-cpu-clos $cpu1 "CLOS 0"
cpu2=$(container-cpus $pod ${pod}c2)
assert-cpu-clos $cpu2 "CLOS 0"
cpu3=$(container-cpus $pod ${pod}c3)
assert-cpu-clos $cpu3 "CLOS 0"

# Delete pod. Verify that each released exclusive CPU gets assigned to
# the shared pool CPU class which is configured with low PCT priority.
delete-pods "$pod"
assert-cpu-clos $cpu0 "CLOS 3"
assert-cpu-clos $cpu1 "CLOS 3"
assert-cpu-clos $cpu2 "CLOS 3"
assert-cpu-clos $cpu3 "CLOS 3"

#
# Container-specific class assignment
#

# Create pod with 4 containers eligible for exclusive CPU allocation,
# 2 of them annotated to have non-default CPU classes. Verify that
# CPUs of the annotated containers get assigned to their respective
# classes and the rest to the default class.
pod=pod1
ANN0="cpu-class.resource-policy.nri.io/container.${pod}c0: class1" \
ANN1="cpu-class.resource-policy.nri.io/container.${pod}c1: class2" \
    CONTCOUNT=4 CPU=2 create guaranteed

cpu0=$(container-cpus $pod ${pod}c0)
assert-cpu-freq $cpu0 class1
cpu1=$(container-cpus $pod ${pod}c1)
assert-cpu-freq $cpu1 class2
cpu2=$(container-cpus $pod ${pod}c2)
assert-cpu-clos $cpu2 "CLOS 0"
cpu3=$(container-cpus $pod ${pod}c3)
assert-cpu-clos $cpu3 "CLOS 0"

# Delete pod. Verify that each released CPU get assigned to
# the shared pool CPU class.
delete-pods "$pod"
assert-cpu-clos $cpu0 "CLOS 3"
assert-cpu-clos $cpu1 "CLOS 3"
assert-cpu-clos $cpu2 "CLOS 3"
assert-cpu-clos $cpu3 "CLOS 3"

# Shared pool CPU class inferred from Guaranteed QoS class container
pod=pod2
ANN0="cpu-class.resource-policy.nri.io/container.${pod}c0: class1" \
    wait="" CONTCOUNT=1 CPU=2500m create guaranteed

wait-assert-last-log \
    'shared pool .* assigned to class' \
    'shared pool .* assigned to class "class1"' \
    "missing shared pool class assignment"

delete-pods --wait "$pod"

wait-assert-last-log \
    'shared pool .* assigned to class' \
    'shared pool .* assigned to class "shared"' \
    "missing shared pool class assignment"

# Shared pool CPU class inferred from Burstable QoS class container
pod=pod3
ANN0="cpu-class.resource-policy.nri.io/container.${pod}c0: class2" \
    wait="" CONTCOUNT=1 CPU=500m create burstable

wait-assert-last-logged \
 'shared pool .* assigned to' \
 'shared pool .* assigned to class "class2"' \
 "missing shared pool class assignment"

delete-pods --wait "$pod"

wait-assert-last-log \
    'shared pool .* assigned to class' \
    'shared pool .* assigned to class "shared"' \
    "missing shared pool class assignment"

# Shared pool CPU class inferred from Burstable QoS class containers,
# less limiting (higher frequency) class winning. Use 2 pods so we can
# inspect intermediate state. First container should win, so we should
# have first annotated class the shared pool class until we remove the
# first container, at which point the seconds class should become
# effective.
pod=pod4
ANN0="cpu-class.resource-policy.nri.io/container.${pod}c0: baseturbo" \
    wait="" CONTCOUNT=1 CPUREQ=500m CPULIM=10 create burstable

wait-assert-last-logged \
    'shared pool "root" assigned to class ' \
    'shared pool "root" assigned to class "baseturbo"' \
    "missing shared pool class assignment"

pod=pod5
ANN0="cpu-class.resource-policy.nri.io/container.${pod}c0: basebase" \
    wait="" CONTCOUNT=1 CPUREQ=500m CPULIM=10 create burstable

wait-assert-last-logged \
    'shared pool "root" assigned to class ' \
    'shared pool "root" assigned to class "baseturbo"' \
    "missing shared pool class assignment"

delete-pods --wait pod4

wait-assert-last-logged \
     'shared pool "root" assigned to class ' \
     'shared pool "root" assigned to class "basebase"' \
     "missing shared pool class assignment"

delete-pods --wait pod5

wait-assert-last-logged \
     'shared pool .* assigned to class ' \
     'shared pool .* assigned to class "shared"' \
     "missing shared pool class reset assignment"


# Same test as before, opposite CPU class annotations, and opposite
# deletion order. So we should have eventually losing class as first
# shared pool class, then the winning one, then the losing one again.
pod=pod6
ANN0="cpu-class.resource-policy.nri.io/container.${pod}c0: basebase" \
    wait="" CONTCOUNT=1 CPUREQ=500m CPULIM=10 create burstable

wait-assert-last-logged \
    'shared pool "root" assigned to class ' \
    'shared pool "root" assigned to class "basebase"' \
    "missing shared pool class assignment"

pod=pod7
ANN0="cpu-class.resource-policy.nri.io/container.${pod}c0: baseturbo" \
    wait="" CONTCOUNT=1 CPUREQ=500m CPULIM=10 create burstable

wait-assert-last-logged \
    'shared pool "root" assigned to class ' \
    'shared pool "root" assigned to class "baseturbo"' \
    "missing shared pool class assignment"

delete-pods --wait pod7

wait-assert-last-logged \
     'shared pool "root" assigned to class ' \
     'shared pool "root" assigned to class "basebase"' \
     "missing shared pool class assignment"

delete-pods --wait pod6

wait-assert-last-logged \
     'shared pool "root" assigned to class ' \
     'shared pool "root" assigned to class "shared"' \
     "missing shared pool class assignment"

#
# Non-eligible container to a CPU class assignment
#

# BestEffort Qos Class

pod=pod8
ANN0="cpu-class.resource-policy.nri.io/container.${pod}c0: class1" \
    wait="" CONTCOUNT=1 create besteffort

verify-container-error $pod ${pod}c0 "CPU class .* invalid for BestEffort QoS class"
delete-pods "$pod"

# An undefined CPU class

pod=pod9
ANN0="cpu-class.resource-policy.nri.io/container.${pod}c0: nosuchclass" \
    wait="" CPU=1 CONTCOUNT=1 create guaranteed

verify-container-error $pod ${pod}c0 "unknown CPU class"

cleanup-test --helm

#
# Configuration validation
#

# Non-existent reserved pool CPU class
RESERVED_CPUCLASS=nonexistent
helm_config=$(COLOCATE_PODS=false \
              DEBUG_LOGGERS="$DEBUG_LOGGERS" \
              CPU_CLASSES="$CPU_CLASSES" \
              SHARED_CPUCLASS="$SHARED_CPUCLASS" \
              RESERVED_CPUCLASS="$RESERVED_CPUCLASS" \
              DEFAULT_EXCLUSIVE_CPUCLASS="$DEFAULT_EXCLUSIVE_CPUCLASS" \
              EXTRA_ENV_OVERRIDE_SYS_CPUFREQ="$OVERRIDE_SYS_CPUFREQ" \
              EXTRA_ENV_OVERRIDE_SST="$OVERRIDE_SST" \
              EXTRA_ENV_OVERRIDE_SST_STATE_DIR="$OVERRIDE_SST_STATE_DIR" \
    instantiate helm-config.yaml) launch_timeout=5s expect_error=1 helm-launch topology-aware

verify-config-status-error 'unknown reserved CPU class \\"nonexistent\\"'

RESERVED_CPUCLASS=reserved
helm-terminate

# Non-existent shared pool CPU class
RESERVED_CPUCLASS=reserved
SHARED_CPUCLASS=nonexistent
helm_config=$(COLOCATE_PODS=false \
              DEBUG_LOGGERS="$DEBUG_LOGGERS" \
              CPU_CLASSES="$CPU_CLASSES" \
              SHARED_CPUCLASS="$SHARED_CPUCLASS" \
              RESERVED_CPUCLASS="$RESERVED_CPUCLASS" \
              DEFAULT_EXCLUSIVE_CPUCLASS="$DEFAULT_EXCLUSIVE_CPUCLASS" \
              EXTRA_ENV_OVERRIDE_SYS_CPUFREQ="$OVERRIDE_SYS_CPUFREQ" \
              EXTRA_ENV_OVERRIDE_SST="$OVERRIDE_SST" \
              EXTRA_ENV_OVERRIDE_SST_STATE_DIR="$OVERRIDE_SST_STATE_DIR" \
    instantiate helm-config.yaml) launch_timeout=5s expect_error=1 helm-launch topology-aware

verify-config-status-error 'unknown shared CPU class \\"nonexistent\\"'

SHARED_CPUCLASS=shared
helm-terminate

# Non-existent default guaranteed CPU class
DEFAULT_EXCLUSIVE_CPUCLASS="nonexistent"

helm_config=$(COLOCATE_PODS=false \
              DEBUG_LOGGERS="$DEBUG_LOGGERS" \
              CPU_CLASSES="$CPU_CLASSES" \
              SHARED_CPUCLASS="$SHARED_CPUCLASS" \
              RESERVED_CPUCLASS="$RESERVED_CPUCLASS" \
              DEFAULT_EXCLUSIVE_CPUCLASS="$DEFAULT_EXCLUSIVE_CPUCLASS" \
              EXTRA_ENV_OVERRIDE_SYS_CPUFREQ="$OVERRIDE_SYS_CPUFREQ" \
              EXTRA_ENV_OVERRIDE_SST="$OVERRIDE_SST" \
              EXTRA_ENV_OVERRIDE_SST_STATE_DIR="$OVERRIDE_SST_STATE_DIR" \
    instantiate helm-config.yaml) launch_timeout=5s expect_error=1 helm-launch topology-aware

verify-config-status-error 'unknown default exclusive CPU class \\"nonexistent\\"'

cleanup-test --helm
