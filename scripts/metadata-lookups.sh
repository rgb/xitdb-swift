#!/usr/bin/env bash
#
# The functions of the library that ask the Swift runtime for the metadata of one of
# the library's own generic types each time they run, held by name to a list kept in the
# repository: scripts/metadata-lookups.txt.
#
#   scripts/metadata-lookups.sh check [list]
#       surveys the object of the release build that is there (the gate calls this right
#       after its plain release build, which is what a client compiles) and compares the
#       names with the list. A function that asks and is not on the list fails the gate
#       and is named: ASKS, status 1. A name on the list that no longer asks fails too,
#       and says to take it off: GONE, status 4. Left on, it would let that function
#       ask again unseen.
#
#   scripts/metadata-lookups.sh survey
#       prints what the survey finds, a name a line, and nothing else: what the list is
#       written from.
#
# Why. A collection is generic over its access (`HashMap<Access>`), and so is the cursor
# under it. A public method of a collection, declared where the access is still a
# parameter, is compiled once for any access, and a client in another module cannot
# compile it again for its own: the body is not offered to it. Where such a method
# calls a method of `Cursor<Access>` that is left as a call, it must hand over the
# metadata of `Cursor<Access>`, has only its own, and calls the type's metadata accessor:
# a lookup in the runtime's table at every call, by a hash of the arguments, some 14 ns
# of a lookup by hash that takes 113 (brief 44). In 0.8.2 ninety-nine functions of the
# eight collections did, every read among them.
#
# What keeps them from it is thirteen `@inline(__always)` on the cursor's own read
# entries (`checkReadable`, `resolved`, `isRoot`, `readPath`, `readPathSlot`,
# `keyHash(of:)`, the getters of `slot` and `count`, and five iterators): with the
# cursor's body compiled into the collection's method there is no call to hand
# metadata to. Each of the thirteen is needed: with any one taken off, between one and
# sixty-nine functions ask again. Nothing a test can observe changes when one does, and
# of the gate's eighteen instruction figures only the one typed read goes through a
# collection. So the names are held here: a mark lost, or a new read entry on the cursor
# written without one, fails by the name of the function that asks.
#
# How. `llvm-objdump -d -r` of the library's release object gives each function with
# the relocations of its calls. A generic type's metadata accessor is a function whose
# mangled name ends in `Ma` and that itself calls the runtime's
# `swift_getGenericMetadata`, straight or through the compiler's
# `__swift_instantiateGenericMetadata`; a type that is not generic has an accessor that
# calls neither. The survey is every other function with a call of one of those
# accessors. A call of the metadata of a type whose arguments are all known where it
# is made (`Cursor<ReadOnly>`) does not go through the accessor: the compiler keeps
# that metadata in a variable of its own after the first call, and such a call is not
# counted, rightly.
#
# The list belongs to one compiler. Which function is left holding a call is the
# optimiser's doing, and another Swift may name another; the step then fails by name,
# here, which is where to learn of it.
#
# COMPARED ON ARM64, on macOS and on Linux: the list was taken there, and the two
# systems give the same names. On any other processor the step surveys, prints the
# names it found and how they differ from the list, says that it compares nothing, and
# passes, whatever the survey met: nothing is claimed there. What the step holds is a
# thing of the source, a mark lost or a read entry written without one, and that shows
# on arm64. (The library built for x86_64 on a Mac gave the same eighteen names,
# surveyed by hand on 2026-12-03; Linux on x86_64 was not run. If a runner's output
# shows the list's names there, a later commit can turn the comparison on.)

set -euo pipefail
cd "$(dirname "$0")/.."

mode=${1:-}
list=${2:-scripts/metadata-lookups.txt}

usage() {
    echo "usage: scripts/metadata-lookups.sh check [list]" >&2
    echo "       scripts/metadata-lookups.sh survey" >&2
    exit 2
}
[ "$mode" = check ] || [ "$mode" = survey ] || usage

# Whether this processor is one the list is compared on.
case "$(uname -m)" in
arm64 | aarch64) compared=yes ;;
*) compared=no ;;
esac

# Where the list is not compared, nothing the survey meets fails the step.
give_up() {
    if [ "$compared" = yes ] || [ "$mode" = survey ]; then
        echo "error: $1" >&2
        exit 1
    fi
    echo "not surveyed on $(uname -m): $1"
    echo "  the list is compared on arm64 only; nothing is claimed here, and the step passes"
    exit 0
}

# The tools: Xcode's on macOS, the toolchain's own on Linux.
if [ "$(uname -s)" = Darwin ]; then
    objdump=(xcrun llvm-objdump)
    demangle=(xcrun swift-demangle)
    xcrun --find llvm-objdump >/dev/null 2>&1 || give_up "no llvm-objdump in the toolchain"
    xcrun --find swift-demangle >/dev/null 2>&1 || give_up "no swift-demangle in the toolchain"
else
    objdump=(llvm-objdump)
    demangle=(swift-demangle)
    command -v llvm-objdump >/dev/null || give_up "no llvm-objdump in the toolchain"
    command -v swift-demangle >/dev/null || give_up "no swift-demangle in the toolchain"
fi

# The library's release object: one file for the whole module.
objects=()
while IFS= read -r object; do objects+=("$object"); done < <(
    find .build/out/Products -maxdepth 2 -name XitDB.o -path '*/Release*' 2>/dev/null | sort
)
# The survey reads what a plain release build leaves: swift build -c release.
[ "${#objects[@]}" -eq 1 ] \
    || give_up "${#objects[@]} release objects of the library under .build/out/Products, not one"

# "mangled name" a line: each function that calls a generic type's metadata accessor.
# A call's relocation names its target: on Mach-O a branch's, on ELF a call's or a
# jump's (arm64), or a procedure linkage's (x86_64), there with an addend after the name.
survey() {
    "${objdump[@]}" -d -r --no-show-raw-insn "${objects[0]}" | awk '
        /^[0-9a-f]+ <.+>:$/ {
            current = $0
            sub(/^[0-9a-f]+ </, "", current)
            sub(/>:$/, "", current)
            if (!(current in known)) { known[current] = 1; order[++functions] = current }
            next
        }
        /ARM64_RELOC_BRANCH26|X86_64_RELOC_BRANCH|R_AARCH64_CALL26|R_AARCH64_JUMP26|R_X86_64_PLT32/ {
            if (current == "") next
            target = $NF
            sub(/[-+]0x[0-9a-f]+$/, "", target)
            calls[current] = calls[current] " " target
            if (target ~ /swift_getGenericMetadata$|swift_instantiateGenericMetadata$/) instantiates[current] = 1
        }
        END {
            for (name in instantiates) if (name ~ /Ma$/) accessor[name] = 1
            for (place = 1; place <= functions; place++) {
                name = order[place]
                if (name in accessor) continue
                count = split(calls[name], called, " ")
                for (each = 1; each <= count; each++) {
                    if (called[each] in accessor) { print name; break }
                }
            }
            accessors = 0
            for (name in accessor) accessors++
            printf "%d functions, %d generic metadata accessors\n", functions, accessors > "/dev/stderr"
        }'
}

found=$(survey 2>.build/metadata-lookups-count.txt | "${demangle[@]}" | sort -u) \
    || give_up "the object could not be read: ${objects[0]}"
counted=$(cat .build/metadata-lookups-count.txt)
# A survey that read nothing would find nothing to fail on: the library has generic
# types, so an object with no accessor of one was not read as it is.
case "$counted" in
"0 functions"* | *", 0 generic metadata accessors" | "")
    give_up "the survey read ${counted:-nothing} in ${objects[0]}, and cannot tell what asks"
    ;;
esac

if [ "$mode" = survey ]; then
    [ -z "$found" ] || echo "$found"
    exit 0
fi

[ -f "$list" ] || {
    echo "error: no list at $list" >&2
    exit 1
}
# The list: a name a line. A line that begins with `#`, and an empty one, is not a name.
listed=$(grep -v -e '^#' -e '^[[:space:]]*$' "$list" | sort -u || true)
asks=$(comm -23 <(echo "$found") <(echo "$listed") | grep . || true)
gone=$(comm -13 <(echo "$found") <(echo "$listed") | grep . || true)
echo "${objects[0]}: $counted; $(echo "$found" | grep -c . || true) functions call one, $(echo "$listed" | grep -c . || true) are listed"

if [ "$compared" = no ]; then
    echo "not compared on $(uname -m): the list was taken on arm64, and is compared there only"
    echo "the functions that ask here:"
    echo "${found:-(none)}" | sed 's/^/    /'
    if [ -z "$asks" ] && [ -z "$gone" ]; then
        echo "they are the ones listed"
    else
        [ -z "$asks" ] || { echo "asks here and is not listed:"; echo "$asks" | sed 's/^/    /'; }
        [ -z "$gone" ] || { echo "listed and does not ask here:"; echo "$gone" | sed 's/^/    /'; }
    fi
    echo "nothing is claimed for this processor, and the step passes"
    exit 0
fi

status=0
if [ -n "$asks" ]; then
    echo "error: ASKS, a function that asks the runtime for generic metadata each time it runs and is not on the list:"
    echo "$asks" | sed 's/^/    /'
    echo "       a read that goes through it pays a lookup in the runtime's table at every call. A cursor's read entry"
    echo "       it calls has lost its @inline(__always), or is new and has none: see the head of this script, and"
    echo "       the comment at the first of them in Sources/XitDB/Cursor/Cursor.swift."
    status=1
fi
if [ -n "$gone" ]; then
    echo "error: GONE, a name on the list that no longer asks:"
    echo "$gone" | sed 's/^/    /'
    echo "       take it off $list, so that it cannot come back unseen."
    [ "$status" -ne 0 ] || status=4
fi
[ "$status" -ne 0 ] || echo "the functions that ask are the ones listed"
exit "$status"
