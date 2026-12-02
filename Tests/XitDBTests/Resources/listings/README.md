# What the original reads from the fixtures

`SHA256SUMS` has, for every `.db` under `fixtures/valid` and `fixtures/inputs`, the SHA-256 of the listing that the
conformance repository's `dump` prints for it through the Zig original: the database's content, moment by moment, in a
text that does not depend on where anything is in the file. `OriginalListingTests` prints the same listing through the
port and holds its digest to the one here, so what the port reads from each of these files is what the original reads.
The listings themselves are eleven megabytes, so they are not kept.

Eight files have no line, because the tool prints no listing for them: `valid/recovery-cut-during-creation-read-only.db`
is a single byte, "too short to be a database"; the four `c2` files of `recover-sound-root-header--port` and its
version 1 twin have a root header that names a trailer whose root slot has a tag no version knows, which the original
does not open ("the file can't be opened: InvalidEnumTag"), and nor does the port; and three are what a creation that
did not finish left (`valid/recover-cut-during-creation--port.v1_cut.db`,
`valid/recover-without-first-commit--port.before_the_data.db` and its `v1_` twin), which the original's `Database.init`
begins by emptying, and since `88c63db` a file opened read-only refuses to be cut ("the file can't be opened:
NonResizable"), in the port as well. Thirty-three listings say that something could not be read, by the original's name for the error, and are here
like the others: ten of them are of five clones that the freeze hazard left, each as an input and as the expected file
that is the input byte for byte, where a position that the size has and the tree does not is `InvalidBTreeNode`, and
eighteen are of the files that the writes through three of those clones leave, which hold the clone still.

They were made with `dump` built from the conformance repository at cfbc254, whose `src/dump.zig` is the one at
d2a80de, the commit the fixtures are copied from, against the original at 89da8e7, with Zig 0.17.1. The four listings
that the fixtures carry, under `fixtures/samples/haxy`, come out of the same build byte for byte. The line for
`valid/put-key-then-value.db`, the one fixture added since, was made on 2026-11-15 with the `dump` that repository had
built on 2026-11-13, after that binary gave the digests here for four other files. The sixteen lines for the freeze
hazard's clones, the fixtures of the conformance commit be73945, were made on 2026-11-15 with the same binary, in a
run over every file that gave the digest already here for each of the other three hundred. The lines that changed
with the fixtures of the conformance commit 40ed434 (four new ones for `recover-cut-during-creation--port`, one changed
and three gone for `recover-without-first-commit--port`, which that commit split) were made on 2026-11-17 with the
same binary, in a run over every file that gave the digest already here for each of the other 312. The nineteen lines
for the files that the fixtures of the conformance commit 0aa572e added (the writes through three of the freeze hazard's
clones, and `concat-stale-slot--port`) were made on 2026-11-17 with the `dump` that repository had built that day, in a
run over every file that gave the digest already here for each of the other 317. Eighteen of them say that something
could not be read.

Since the conformance commit 62ef163 the tool says which commits it was built from. The whole file was made again on
2026-11-17 with a `dump` that says of itself, by `dump --version`, `xitdb 274418f6ac1c37bccbe7e8e6f212dc123bca4843,
conformance 9bc6a94f02b89cd2bf5be9cf268374a398128fd7`: the original at 274418f, and the conformance repository two
commits past 62ef163, with the same `src/dump.zig` and the same fixtures. Each of the 336 lines that were here came
out the same, so every line of this file is what the original at 274418f reads; and fourteen are new, for the
databases of the two `recover-sound-root-header` scripts that open. To make them again, from `Resources`:

    for f in fixtures/inputs/*.db fixtures/valid/*.db; do
        dump "$f" > listing.txt 2> /dev/null
        [ -s listing.txt ] && echo "$(shasum -a 256 < listing.txt | cut -d' ' -f1)  ${f#fixtures/}"
    done > listings/SHA256SUMS

The fixtures of the conformance commit 5fbd20f follow the original to `88c63db`. The whole file was made again on
2026-12-01, by the loop above, with a `dump` the conformance session built in a side tree, which says of itself `xitdb
88c63db52169fec4e377cd1904cd6fee97480766, conformance 70605033012f21932723a98bfbd2cf092d0ddc61`. That is the conformance
repository at 7060503, three commits before 5fbd20f, with the same `src/dump.zig`. Of the 350 lines that were here, 347
came out the same, the six sorted fixtures' among them, whose bytes changed and whose listings did not, since nothing
reads the slot that changed. Three are gone: the three files above that a creation left unfinished, which until
`88c63db` were listed as databases without a first commit, each with one thing that could not be read. Fourteen are new,
for the databases of the ten scripts added with the pin; three of those say that something could not be read (a hashed
entry whose slots have a tag no version knows, and the two trees deeper than 64 nodes), so thirty-four listings still
do. 361 lines in all.

The fixtures' expected files change when the fixtures follow another commit of the original, and this file with them.

The fixtures of the conformance commit c8d76f4 are still the original's at `88c63db`. One script left them,
`write-if-empty-emptied-slot`, which is a pair under `port-differs` since the original's author declined that change,
and `path-api-edges--port` lost the corner that is the other pair. The whole file was made again on 2026-12-02, by the
loop above, with the `dump` in the conformance repository, which says of itself `xitdb
88c63db52169fec4e377cd1904cd6fee97480766, conformance c8d76f4ec97ff2a63fdf5e064f3e8232a9f9320d`: the commit the
fixtures are copied from. Of the 361 lines that were here, 359 came out the same; the line of
`valid/path-api-edges--port.db` changed with its file; and the line of `valid/write-if-empty-emptied-slot.db` is gone
with it, which was one of the thirty-four that said something could not be read, so thirty-three do. 360 lines in all.
