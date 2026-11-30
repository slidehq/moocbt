#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only

# ./genconfig.sh - generate C header for setting the correct preprocessor definitions for the kernel version
# Usage ./genconfig.sh <kernel version> <make flags>
# The make flags are used for determining concurrency for the feature tests, it pulls out the value of the -j flag.
# ./genconfig.sh `uname -r` "-j4", four threads for running feature tests
# ./genconfig.sh `uname -r` "-i -j4 -d", doesn't care about other flags present

SRC_DIR=$(dirname "$0")
OUTPUT_FILE=$SRC_DIR/kernel-config.h
FEATURE_TEST_DIR="$SRC_DIR/configure-tests/feature-tests"
FEATURE_TEST_FILES="$FEATURE_TEST_DIR/*.c"
SYMBOL_TESTS_FILE="$SRC_DIR/configure-tests/symbol-tests"
KERNEL_VERSION=$(uname -r)
MAX_THREADS=$(echo "$2" | sed -E 's/.*-j\s*([0-9]+).*/\1/')
if ! [[ "$MAX_THREADS" =~ '^[0-9]+$' ]]; then # if there was no -j flag provided, default to the number of processors
	MAX_THREADS=$(getconf _NPROCESSORS_ONLN)
fi

if [ ! -z "$1" ]; then
	KERNEL_VERSION="$1"
fi

# DKMS ignores PRE_BUILD's exit status and builds anyway, so on failure the header is what stops a DKMS build:
# fail() leaves one that holds only an #error with the reason, which also puts the reason in DKMS's make.log. It has
# no #endif, so src/Makefile regenerates it next time. Every check must run before the real header is written.
rm -f $OUTPUT_FILE

# fail <message>...: print each message as an error, leave the #error header, and exit.
fail() {
	local MESSAGE
	for MESSAGE in "$@"; do
		echo "error: $MESSAGE" >&2
	done
	MESSAGE=$(printf '%s; ' "$@")
	printf '#error "moocbt: %s"\n' "$(printf '%s' "${MESSAGE%; }" | sed 's/[\\"]/\\&/g')" > $OUTPUT_FILE
	exit 1
}

# real_addresses <symbol>: the symbol's addresses in $SYSTEM_MAP_FILE, leaving out all-zero ones. Zeros mean
# hidden (unprivileged /proc/kallsyms) or absent; none of configure-tests/symbol-tests really sits at 0.
real_addresses() {
	grep " $1$" "$SYSTEM_MAP_FILE" | awk '{print $1}' | grep -v '^0*$'
}

# MOOCBT_SYSTEM_MAP_SEARCH (space-separated paths) replaces the System.map search list; the tests use it.
if [ -n "$MOOCBT_SYSTEM_MAP_SEARCH" ]; then
	read -r -a SYSTEM_MAP_FILE_VARIANTS <<< "$MOOCBT_SYSTEM_MAP_SEARCH"
else
	SYSTEM_MAP_FILE_VARIANTS=(
		"/lib/modules/${KERNEL_VERSION}/System.map"
		"/boot/System.map-${KERNEL_VERSION}"
		"/usr/lib/debug/boot/System.map-${KERNEL_VERSION}"
	)
fi

SYSTEM_MAP_UNREADABLE=""
SYSTEM_MAP_STUB=""
for FILE_VARIANT in ${SYSTEM_MAP_FILE_VARIANTS[@]}; do
	if [ -f "$FILE_VARIANT" ] && [ ! -r "$FILE_VARIANT" ]; then
		echo "$FILE_VARIANT exists but is not readable"
		SYSTEM_MAP_UNREADABLE=1
		continue
	fi
	if [ -f "$FILE_VARIANT" ] && grep -q '__per_cpu_start' "$FILE_VARIANT"; then
		SYSTEM_MAP_FILE="$FILE_VARIANT"
		break
	fi
	if [ -f "$FILE_VARIANT" ] && [ -z "$SYSTEM_MAP_STUB" ]; then
		SYSTEM_MAP_STUB="$FILE_VARIANT"
	fi
done

if [ -z "$SYSTEM_MAP_FILE" ]; then
	if [ "$(uname -r)" == "${KERNEL_VERSION}" ]; then
		if [ -n "$SYSTEM_MAP_UNREADABLE" ]; then
			echo "no readable System.map file for current kernel version; using /proc/kallsyms"
		elif [ -n "$SYSTEM_MAP_STUB" ]; then
			echo "${SYSTEM_MAP_STUB} has no symbols (a stub); using /proc/kallsyms"
		else
			echo "System.map file not found for current kernel version; using /proc/kallsyms"
		fi
		SYSTEM_MAP_FILE="/proc/kallsyms"
	elif [ -n "$SYSTEM_MAP_UNREADABLE" ]; then
		fail "no readable System.map file for kernel version ${KERNEL_VERSION}" \
			"try as root (sudo make) to read it; if it is a stub without symbols (Debian), install the kernel's -dbg package"
	elif [ -n "$SYSTEM_MAP_STUB" ]; then
		fail "System.map file not found for kernel version ${KERNEL_VERSION}" \
			"${SYSTEM_MAP_STUB} has no symbols (a stub, as on Debian); install the kernel's -dbg package for a full System.map"
	else
		fail "System.map file not found for kernel version ${KERNEL_VERSION}"
	fi
fi

echo "using System.map file: ${SYSTEM_MAP_FILE}"

# Every symbol address is relocated against kfree's, so without a real kfree address all of them are wrong.
# A map with no kfree line is incomplete; /proc/kallsyms shows zeros to non-root users, and to root without
# CAP_SYSLOG or with kptr_restrict=2.
if ! grep -q " kfree$" "$SYSTEM_MAP_FILE"; then
	fail "no kfree symbol in ${SYSTEM_MAP_FILE}: it is incomplete or not the System.map for kernel ${KERNEL_VERSION}" \
		"reinstall the kernel image, or install a full System.map (on Debian, the kernel's -dbg package)"
fi
if [ -z "$(real_addresses kfree)" ]; then
	BUILD_UID=$(id -u 2>/dev/null) || BUILD_UID=$EUID
	if [ "$BUILD_UID" = "0" ]; then
		fail "no kfree address in ${SYSTEM_MAP_FILE}: kernel symbol addresses are hidden" \
			"they are hidden even from root (kernel.kptr_restrict=2, or no CAP_SYSLOG, e.g. in a container)" \
			"provide a readable /boot/System.map-${KERNEL_VERSION} (on Debian, install the kernel's -dbg package)"
	fi
	fail "no kfree address in ${SYSTEM_MAP_FILE}: kernel symbol addresses are hidden" \
		"build as root (sudo make), or provide a readable /boot/System.map-${KERNEL_VERSION}"
fi

echo "generating configurations for kernel-${KERNEL_VERSION}"

MANIFEST_FILE="$(mktemp)"

echo "//The values in this file should be generated by the build process. Do not alter." >> $OUTPUT_FILE
echo "" >> $OUTPUT_FILE
echo "#ifndef MOOCBT_KERNEL_CONFIG_H" >> $OUTPUT_FILE
echo "#define MOOCBT_KERNEL_CONFIG_H" >> $OUTPUT_FILE
echo "" >> $OUTPUT_FILE

make -s -C $FEATURE_TEST_DIR clean KERNELVERSION=$KERNEL_VERSION

run_one_test() {
	local TEST="$(basename $1 .c)"
	local MACRO_NAME="HAVE_$(echo ${TEST} | awk '{print toupper($0)}')"
	local PREFIX="performing configure test: $MACRO_NAME -"
	if make -C $FEATURE_TEST_DIR TEST=$TEST KERNELVERSION=$KERNEL_VERSION &>/dev/null ; then
		echo "$PREFIX present"
		echo "#define $MACRO_NAME" >> $OUTPUT_FILE
		printf '\tFEATURE("%s", 1) \\\n' "$TEST" >> $MANIFEST_FILE
	else
		echo "$PREFIX not present"
		printf '\tFEATURE("%s", 0) \\\n' "$TEST" >> $MANIFEST_FILE
	fi
}
export -f run_one_test
export FEATURE_TEST_DIR
export KERNEL_VERSION
export OUTPUT_FILE
export MANIFEST_FILE

ls -1 -q $FEATURE_TEST_FILES | xargs -P "$MAX_THREADS" -d"\n" -I {} bash -c 'run_one_test {}'

make -s -C $FEATURE_TEST_DIR clean KERNELVERSION=$KERNEL_VERSION

echo "" >> $OUTPUT_FILE
echo "#define MOOCBT_BUILD_FEATURE_LIST(FEATURE) \\" >> $OUTPUT_FILE
LC_ALL=C sort "$MANIFEST_FILE" >> $OUTPUT_FILE
echo "" >> $OUTPUT_FILE
rm -f "$MANIFEST_FILE"

SYMBOL_MANIFEST_FILE="$(mktemp)"

while read SYMBOL_NAME; do
	if [ -z "$SYMBOL_NAME" ]; then
		continue
	fi

	MACRO_NAME="$(echo ${SYMBOL_NAME} | awk '{print toupper($0)}')_ADDR"
	SYMBOL_ADDR=$(real_addresses "$SYMBOL_NAME")
	if [ -z "$SYMBOL_ADDR" ]; then
		SYMBOL_ADDR="0"
	fi
	echo "#define $MACRO_NAME 0x$SYMBOL_ADDR" >> $OUTPUT_FILE
	if [ "$SYMBOL_ADDR" != "0" ]; then
		echo "performing $SYMBOL_NAME lookup - present"
		PRESENT=1
	else
		echo "performing $SYMBOL_NAME lookup - not present"
		PRESENT=0
	fi
	printf '\tSYMBOL("%s", %d) \\\n' "$SYMBOL_NAME" "$PRESENT" >> $SYMBOL_MANIFEST_FILE
done < $SYMBOL_TESTS_FILE

# Detect whether the CPU building the module supports IBT.
#
# Use "FORCE_IBT=1" or "FORCE_IBT=0" environment variables to force enable
# building with or without IBT support respectively. Leave the environment
# variable unset to fallback to detecting with the current system's CPU.
case "$FORCE_IBT" in
	1)
		echo "performing configure test: BUILD_CPU_HAS_IBT_FORCE_ON - present"
		echo "#define BUILD_CPU_HAS_IBT_FORCE_ON" >> $OUTPUT_FILE
		;;
	0)
		echo "performing configure test: BUILD_CPU_HAS_IBT_FORCE_OFF - present"
		echo "#define BUILD_CPU_HAS_IBT_FORCE_OFF" >> $OUTPUT_FILE
		;;
	*)
		if [ -n "$FORCE_IBT" ]; then
			echo "warning: ignoring invalid FORCE_IBT='$FORCE_IBT' (expected 0 or 1)"
		fi
		;;
esac

if grep -qw ibt /proc/cpuinfo 2>/dev/null; then
	echo "performing configure test: BUILD_CPU_HAS_IBT - present"
	echo "#define BUILD_CPU_HAS_IBT" >> $OUTPUT_FILE
else
	echo "performing configure test: BUILD_CPU_HAS_IBT - not present"
fi

echo "" >> $OUTPUT_FILE
echo "#define MOOCBT_BUILD_SYMBOL_LIST(SYMBOL) \\" >> $OUTPUT_FILE
LC_ALL=C sort "$SYMBOL_MANIFEST_FILE" >> $OUTPUT_FILE
echo "" >> $OUTPUT_FILE
rm -f "$SYMBOL_MANIFEST_FILE"

echo "" >> $OUTPUT_FILE
echo "#endif" >> $OUTPUT_FILE

