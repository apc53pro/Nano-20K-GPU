#pragma once

#include "nano_gpu/hw/host_link.hpp"
#include "nano_gpu/hw/resources.hpp"
#include "nano_gpu/reference.hpp"

#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <vector>

namespace nano_gpu::hw {

// Provisional ABI N20K-SYS-0.4, shared by RTL and the current host software.
// Every integer is little-endian; every heap structure is four-byte aligned.
constexpr std::size_t packet_header_bytes = 16;
constexpr std::size_t maximum_packet_payload = 1024;
static_assert(maximum_packet_payload == host_max_payload_bytes);
// Worst case:239 literal words plus60 descriptors =1016 encoded bytes.
constexpr std::size_t maximum_upload_decoded_bytes = 956;
// Draw records are 3 to 26 words; docs/hardware/compact-records.md defines them.
constexpr unsigned minimum_record_words = 3;
constexpr unsigned maximum_record_words = 26;
constexpr std::size_t maximum_record_bytes = 4 * maximum_record_words;
constexpr std::size_t pass_descriptor_bytes = 32;
constexpr std::size_t tile_entry_bytes = 8;
constexpr std::uint32_t pass_descriptor_magic = 0x3153504eu; // "NPS1"
constexpr std::uint32_t maximum_pass_references = 1u << 20;
constexpr std::uint32_t maximum_primitive_records = 16384;

// Record words, in order; the header tells which bracketed ones are present:
//   header      23:0 R,G,B; 25:24 kind (Triangle=0,Rect=1,Line=2,Sprite=3);
//               26 second triangle; 27 textured; 28 key/pitch word;
//               29 scissor; 30 corner colors; 31 depth.
//   [scissor]   x0|y0<<16, x1|y1<<16 in pixels, end exclusive.
//   [texture]   20:0 base/4; 24:21 log2 width; 28:25 log2 height;
//               29/30 repeat U/V.
//   [key/pitch] 15:0 RGB565 key; 31:16 pitch/4 (else pitch = 2*width).
//   points      13:0 x, 29:16 y, Q4. First point also carries 14 color
//               write, 15 depth test, 30 depth write, 31 key enable; the
//               second 15:14 depth function, 30 cull negative area and
//               31 effects word.
//   [effects]   23:0 added R,G,B; 28:24 opacity 0..16; 30:29 blend
//               (Replace=0,Opacity=1,Additive=2,Darken=3); 31 zero.
//   [depth]     textured triangle: plane; other triangle: D24*256 per corner;
//               rectangle, line, sprite: one D24*256 constant.
//   [colors]    R,G,B per corner; 31:24 amount of the added color.
//   [q,u,v]     planes of a textured triangle.
// A plane is {value at the third corner, step x, step y}. Except for a depth
// value each word holds a 28-bit signed mantissa and a shift k: m*16*2^k.
// Two triangles form a strip (0,1,2),(1,2,3) sharing every plane.
//
// Pass descriptor: magic,target,load flags(bit0=colorCLEAR,bit1=depthCLEAR,
// bit2=depthDISCARD: depth is never stored and becomes invalid,
// bit3=SKIP: tiles with no references keep their contents untouched),
// clearRGB565,clearD24,tileTableAddress,tileCount(300),reservedZero (all u32).
// Tile table: 300 {listAddress,count} u32 pairs. Empty lists have address zero.
// Each nonempty list is an ordered array of u32 record references: byte
// address in bits 22:0, record length in words in bits 28:24, others zero.
struct PassDescriptor {
    int target = 1;
    LoadOp color_load = LoadOp::Clear;
    LoadOp depth_load = LoadOp::Clear;
    std::uint16_t clear_color = 0;
    std::uint32_t clear_depth = depth_max;
    std::uint32_t tile_table_address = 0;
    StoreOp depth_store = StoreOp::Store;
    bool skip_empty_tiles = false;
};
struct TileEntry {
    std::uint32_t address = 0;
    std::uint32_t count = 0;
};
struct DecodedRecord {
    // What the record draws, in order: at most two triangles or one 2D
    // primitive. Empty when nothing is left to draw (zero area, culled or
    // outside its scissor and the screen).
    std::vector<Primitive> primitives;
    std::optional<TextureDescriptor> texture;
};
// Two triangles (0,1,2) and (1,2,3) in one record. Planes are anchored at
// point 2, as in TriangleSource.
struct TriangleStrip {
    std::array<Point, 4> points{};
    std::array<std::uint32_t, 4> depth{};
    std::array<Color, 4> colors{};
    std::array<std::uint8_t, 4> added{};
    Plane depth_plane{}, q{}, u{}, v{};
    bool cull_negative = false;
};
// The same two triangles as separate sources. The second one lists its
// corners as (1,3,2), which keeps the anchor last and undoes the strip's
// alternating winding.
std::array<TriangleSource, 2> split_strip(const TriangleStrip& strip);
// Encoded size in bytes.
std::size_t record_bytes(const Primitive& primitive);
struct RecordReference {
    std::uint32_t address = 0;
    unsigned words = 0;
};
std::uint32_t encode_reference(std::uint32_t address, std::size_t bytes);
RecordReference decode_reference(std::uint32_t word);

std::uint16_t read_u16(const std::vector<std::uint8_t>& bytes, std::size_t offset);
std::uint32_t read_u32(const std::vector<std::uint8_t>& bytes, std::size_t offset);
std::int32_t read_i32(const std::vector<std::uint8_t>& bytes, std::size_t offset);
std::int64_t read_i64(const std::vector<std::uint8_t>& bytes, std::size_t offset);
void write_u16(std::vector<std::uint8_t>& bytes, std::size_t offset, std::uint16_t value);
void write_u32(std::vector<std::uint8_t>& bytes, std::size_t offset, std::uint32_t value);
void write_i32(std::vector<std::uint8_t>& bytes, std::size_t offset, std::int32_t value);
void write_i64(std::vector<std::uint8_t>& bytes, std::size_t offset, std::int64_t value);

void validate_heap_range(std::uint32_t address, std::uint64_t length,
                         unsigned alignment = 4);
std::uint32_t texture_extent(const TextureDescriptor& texture);
std::vector<std::uint8_t> encode_packet(Opcode opcode, std::uint32_t sequence,
                                       const std::vector<std::uint8_t>& payload = {});
struct HeapUpload {
    std::uint32_t address = 0;
    bool overlap = false;
    std::vector<std::uint8_t> bytes;
};
// The sole WRITE_HEAP payload representation: address, decoded byte count,
// then descriptor/payload groups of up to four little-endian u32 words.
// Codes0/1/2/3 denote zero/sign-extended8/sign-extended16/literal32. The last
// word is zero-padded by the encoder; only the declared bytes are written.
// Unused final descriptor codes must be zero; no trailing bytes are accepted.
// Bit 31 of the byte count marks an upload that may run while a pass draws:
// the caller promises that this pass reads none of the written bytes.
std::vector<std::uint8_t> encode_heap_upload(std::uint32_t address,
                                          const std::vector<std::uint8_t>& bytes,
                                          bool overlap = false);
HeapUpload decode_heap_upload(const std::vector<std::uint8_t>& payload);
std::vector<std::uint8_t> encode_record(const Primitive& primitive,
                                        std::optional<TextureDescriptor> texture = {});
// Encode records from what they carry, including ones that draw nothing.
std::vector<std::uint8_t> encode_triangle(const TriangleSource& source, const RenderState& state,
                                          std::optional<TextureDescriptor> texture = {});
std::vector<std::uint8_t> encode_strip(const TriangleStrip& strip, const RenderState& state,
                                       std::optional<TextureDescriptor> texture = {});
DecodedRecord decode_record(const std::vector<std::uint8_t>& bytes);
std::vector<std::uint8_t> encode_pass_descriptor(const PassDescriptor& descriptor);
PassDescriptor decode_pass_descriptor(const std::vector<std::uint8_t>& bytes);
TileEntry decode_tile_entry(const std::vector<std::uint8_t>& bytes);

// COPY_RECT payload is 56 bytes, all fields u32/i32 in this order:
// sourceKind(0=physicalFramebuffer,1=heapImage),sourceBuffer,targetBuffer,
// sourceX,sourceY,destinationX,destinationY,width,height,
// textureDescriptor{base,width,height,pitch},reservedZero.
struct CopyCommand {
    bool image_source = false;
    int source = 0;
    int target = 1;
    Point source_origin{};
    Point destination_origin{};
    int width = 0;
    int height = 0;
    TextureDescriptor image{};
};
constexpr std::size_t copy_payload_bytes = 56;
// The GPU does not clip COPY. A copy with zero width or height is a no-op
// whatever its origins; any other copy must lie entirely inside its source
// (framebuffer or heap image) and the 640x480 destination.
bool copy_command_empty(const CopyCommand& command);
bool copy_command_in_bounds(const CopyCommand& command);
// Host-side clipping that preserves the source/destination pixel
// correspondence. Returns false when nothing remains (the command is then
// left unchanged and need not be sent).
bool clip_copy_command(CopyCommand& command);
std::vector<std::uint8_t> encode_copy_command(const CopyCommand& command);
CopyCommand decode_copy_command(const std::vector<std::uint8_t>& bytes);

// CPU-side program memory is not GPU storage. compile_pass serializes/uploads
// all resources and records once, then SUBMIT_PASS and FENCE(token=sequence).
// WRITE_HEAP uses encode_heap_upload(); all uploads have the same encoding.
// SUBMIT_PASS payload: u32 descriptorAddress; FENCE payload: u32 hostToken.
struct HostProgram {
    std::vector<std::uint8_t> bytes;
    std::uint32_t descriptor_address = 0;
    std::uint32_t next_sequence = 1;
    std::uint32_t fence_sequence = 0;
    std::uint32_t fence_token = 0;
    std::uint64_t upload_bytes = 0;
    std::uint64_t reference_count = 0;
    std::uint64_t heap_bytes_used = 0;
    std::uint64_t texture_upload_bytes = 0;
    std::uint64_t resident_texture_bytes = 0;
};
HostProgram compile_pass(const Pass& pass, std::uint32_t first_sequence = 1);

// CPU driver resource cache, not additional FPGA memory. Texture snapshots are
// compared exactly, including detection of writes through a mutable Image alias.
// Textures occupy a persistent heap prefix; records/bins use its transient tail.
// There is one outstanding program: call complete() only after its matching
// successful FENCE. compile() then safely reuses transient storage. Call reset()
// after abort/reset, failed delivery, or external writes into this allocator's
// heap. Before reusing addresses, the caller must quiesce older device work.
// The device must invalidate texture tags before executing a newly uploaded
// pass: changed contents and heap compaction can reuse a physical descriptor.
class HostPassCompiler {
public:
    HostPassCompiler();
    ~HostPassCompiler();
    HostPassCompiler(const HostPassCompiler&) = delete;
    HostPassCompiler& operator=(const HostPassCompiler&) = delete;
    HostPassCompiler(HostPassCompiler&&) noexcept;
    HostPassCompiler& operator=(HostPassCompiler&&) noexcept;
    HostProgram compile(const Pass& pass, std::uint32_t first_sequence = 1);
    void complete();
    void reset();
private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

} // namespace nano_gpu::hw
