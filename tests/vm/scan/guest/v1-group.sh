# v1-group.sh NAME COMMAND...
#
# Run COMMAND in the group NAME of the v1 memory hierarchy, which is charged for
# what it uses. Its cgroup of v2 stays.
set -eu
# A transient service has next to no PATH.
export PATH=/run/current-system/sw/bin

mkdir -p "/cgroup-v1/$1"
echo $$ > "/cgroup-v1/$1/cgroup.procs"
shift
exec "$@"
