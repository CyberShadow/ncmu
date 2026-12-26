/**
 * The `mapping` word of the kernel's `struct page` of page frames.
 *
 * `struct page` of frame N is at vmemmap_base + N * sizeof(struct page) (the
 * sparse virtual memory map of x86-64). Only `mapping` is taken: what a frame
 * is comes from /proc/kpageflags and /proc/kpagecount, never from here.
 *
 * Safety rules: read-only; the words are not followed here and may be anything.
 * A part that cannot be read gives `unreadMapping`, and a read that succeeds
 * may still give zeros.
 */
module ncmu.kernel.memmap;

import ncmu.kernel.data : word;
import ncmu.kernel.kcore : Reader, ReadStatus;
import ncmu.kernel.layout : PageLayout;

/// Stands for the word of a frame whose `struct page` could not be read. As all
/// its low bits are set, it is no pointer.
enum ulong unreadMapping = ulong.max;

/// Failed parts of a read are narrowed down to pieces of this size.
private enum piece = 4096;

/// What one worker reads `struct page`s with. `buffer` holds those of the most
/// frames that are asked for at once.
struct Memmap(File)
{
    Reader!File* reader;
    ulong base;
    PageLayout layout;
    ubyte[] buffer;

    /// Set `mappings` to the words of the frames from `first` on.
    void read(ulong first, ulong[] mappings) @nogc nothrow
    {
        auto bytes = buffer[0 .. mappings.length * layout.size];
        reader.readPieces(base + first * layout.size, bytes, piece,
            (offset, length, status) {
                for (auto frame = offset / layout.size;
                    frame * layout.size < offset + length; ++frame)
                    *cast(ulong*)(bytes.ptr + frame * layout.size + layout.mapping) =
                        unreadMapping;
            });
        foreach (i, ref mapping; mappings)
            mapping = word!ulong(bytes, i * layout.size + layout.mapping);
    }
}
