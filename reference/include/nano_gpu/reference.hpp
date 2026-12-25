#pragma once

#include <array>
#include <cstdint>
#include <memory>
#include <optional>
#include <variant>
#include <vector>

namespace nano_gpu {

constexpr int screen_width = 640;
constexpr int screen_height = 480;
constexpr int tile_size = 32;
constexpr int tile_columns = 20;
constexpr int tile_rows = 15;
constexpr int tile_count = tile_columns * tile_rows;
constexpr std::uint32_t depth_max = 0x00ffffff;

struct Point {
    int x = 0;
    int y = 0;
};
inline bool operator==(Point a, Point b) { return a.x == b.x && a.y == b.y; }
inline bool operator!=(Point a, Point b) { return !(a == b); }

struct Bounds {
    int x0 = 0;
    int y0 = 0;
    int x1 = screen_width;
    int y1 = screen_height;
    bool empty() const { return x0 >= x1 || y0 >= y1; }
    bool contains(int x, int y) const { return x >= x0 && y >= y0 && x < x1 && y < y1; }
};
Bounds intersect(Bounds a, Bounds b);

struct Color {
    std::uint8_t r = 255;
    std::uint8_t g = 255;
    std::uint8_t b = 255;
};
Color expand_rgb565(std::uint16_t value);
std::uint16_t pack_rgb565(Color color);
Color modulate(Color texture, Color color);
// round((texture*color + added*amount) / 255) per channel, saturated at 255.
Color modulate_add(Color texture, Color color, Color added, std::uint8_t amount);

enum class AddressMode { Clamp, Repeat };
enum class DepthFunc { Less, LessEqual, Always };
enum class ShadeMode { Flat, Gouraud, TextureReplace, TextureFlatModulate, TextureGouraudModulate };
// How a finished pixel combines with the stored one, per RGB565 channel:
//   min(channel maximum, (new*A + old*B + 128) >> 8), with
//   Opacity A=16*opacity B=256-A; Additive A=16*opacity B=256;
//   Darken A=0 B=new channel expanded to 8 bits plus its top bit.
enum class Blend { Replace, Opacity, Additive, Darken };
constexpr unsigned opacity_max = 16;
std::uint16_t blend_rgb565(std::uint16_t stored, std::uint16_t incoming, Blend blend, unsigned opacity);
enum class LoadOp { Load, Clear };
// Discard leaves the external depth attachment unchanged and invalid.
enum class StoreOp { Store, Discard };
enum class RenderMode { Tiled, TiledReverse, Monolithic, HardwareBlocks };

// Generic bounded RGB565 image. Texture bindings additionally require POT sizes.
class Image {
public:
    Image(int width, int height, int pitch_bytes = 0);
    // Metadata carried by a fetched GPU descriptor. It has no host pixels;
    // sampling it is an error, so the system model must use its SDRAM port.
    static std::shared_ptr<const Image> descriptor(int width, int height, int pitch_bytes = 0);
    int width() const { return width_; }
    int height() const { return height_; }
    int pitch_bytes() const { return pitch_bytes_; }
    std::uint16_t& at(int x, int y);
    std::uint16_t at(int x, int y) const;
    std::uint16_t sample(int x, int y, AddressMode u, AddressMode v) const;
    bool texture_compatible() const;
private:
    Image(int width, int height, int pitch_bytes, bool allocate_pixels);
    int width_;
    int height_;
    int pitch_bytes_;
    std::vector<std::uint16_t> pixels_;
};

struct RenderState {
    Bounds scissor{};
    bool color_write = true;
    bool depth_test = true;
    bool depth_write = true;
    DepthFunc depth_func = DepthFunc::Less;
    ShadeMode shade = ShadeMode::Flat;
    Color color{};
    std::shared_ptr<const Image> texture;
    AddressMode address_u = AddressMode::Clamp;
    AddressMode address_v = AddressMode::Clamp;
    std::optional<std::uint16_t> color_key;
    Blend blend = Blend::Replace;
    unsigned opacity = opacity_max; // 0..16; Opacity and Additive only.
    // TextureGouraudModulate only: each corner carries how much of this color
    // to add (ScreenVertex::added), before blending. Black adds nothing.
    Color added_color{0, 0, 0};
};
bool adds_color(const RenderState& state);
RenderState overlay_state(Color color = {});

struct ScreenVertex {
    long double x = 0;
    long double y = 0;
    long double depth = 0; // Normalized projected depth, not eye-space Z.
    long double w = 1;
    long double u = 0;
    long double v = 0;
    long double r = 255;
    long double g = 255;
    long double b = 255;
    long double added = 0; // 0..255 of RenderState::added_color.
};

struct ClipVertex {
    long double x = 0;
    long double y = 0;
    long double z = 0;
    long double w = 1;
    long double u = 0;
    long double v = 0;
    long double r = 255;
    long double g = 255;
    long double b = 255;
    long double added = 0; // 0..255 of RenderState::added_color.
};

struct Plane {
    std::int64_t seed = 0;
    std::int64_t step_x = 0;
    std::int64_t step_y = 0;
    std::int64_t at(int delta_x, int delta_y) const;
};
struct Edge {
    std::int32_t a = 0;
    std::int32_t b = 0;
    std::int32_t c = 0;
    bool inclusive = false;
};
// What a triangle record tells the GPU (docs/hardware/compact-records.md).
// Everything else in Triangle is derived from it, by the GPU and here alike.
// `points` are Q4 in record order; the third one anchors every plane.
struct TriangleSource {
    std::array<Point, 3> points{};
    // Untextured triangles: one value per corner.
    std::array<std::uint32_t, 3> depth{};     // D24 code * 256
    std::array<Color, 3> colors{};
    std::array<std::uint8_t, 3> added{};      // Amount of the added color.
    // Textured triangles: `seed` is the value at the third corner, the steps
    // are per pixel. The depth seed is D24 * 256 and its steps are Q16 codes;
    // every other value must be representable (see scaled_value).
    Plane depth_plane{}, q{}, u{}, v{};
    bool cull_negative = false;
};
constexpr int maximum_point = 16375; // Q4; pixel 1023 is the last reachable one.
struct Triangle {
    std::array<Point, 3> snapped{}; // Q4 subpixel coordinates.
    std::array<Edge, 3> edges{};
    Bounds bounds{};              // Also defines the immutable plane anchor.
    RenderState state{};
    Plane z{}, r{}, g{}, b{}, q{}, u{}, v{}, added{};
    TriangleSource source{};
};
struct Rect {
    Bounds bounds{};
    RenderState state = overlay_state();
    std::uint32_t depth = 0;
};
struct Line {
    Point a{}, b{};
    RenderState state = overlay_state();
    std::uint32_t depth = 0;
};
// Texture pixels one to one. TextureFlatModulate tints them with state.color;
// Flat and TextureReplace draw them unchanged.
struct Sprite {
    Bounds bounds{};
    int source_x = 0;
    int source_y = 0;
    RenderState state = overlay_state();
    std::uint32_t depth = 0;
};
using Primitive = std::variant<Triangle, Rect, Line, Sprite>;
using TileBins = std::array<std::vector<std::size_t>, tile_count>;

std::int64_t round_even(long double value);
std::int64_t divide_round_even(std::int64_t numerator, std::int64_t denominator);
// Plane registers keep only the bits a value between the corners can need and
// wrap beyond them, which slivers with saturated gradients reach.
constexpr int depth_plane_bits = 42, color_plane_bits = 28, q_plane_bits = 40, uv_plane_bits = 45;
constexpr std::int64_t wrap_plane(std::int64_t value, int bits) {
    const auto sign = std::uint64_t{1} << (bits - 1);
    const auto kept = static_cast<std::uint64_t>(value) & ((sign << 1) - 1);
    return static_cast<std::int64_t>(kept ^ sign) - static_cast<std::int64_t>(sign);
}
std::uint32_t depth_code(std::int64_t q16);
std::uint8_t color_code(std::int64_t q16);
int floor_q16(std::int32_t value);
std::optional<Triangle> setup_triangle(std::array<ScreenVertex, 3> vertices,
                                      const RenderState& state = {});
// The nearest value a record plane word can hold: a 28-bit signed mantissa
// times 16 * 2^k with k at most 11.
std::int64_t scaled_value(std::int64_t value);
// The setup the GPU derives from a triangle record. Returns no triangle for
// zero area, culled negative area or an empty window. Values from corners
// (depth as D24 * 256, colors as channel * 256) become Q16 planes:
//   G = sign(N) * min(floor(|N|*4096/|area| + 1/2), 2^42-1), with
//   N_x = D1*(Y2-Y0) - D2*(Y1-Y0), N_y = D2*(X1-X0) - D1*(X2-X0), Di = Vi-V0.
// Every plane is evaluated from the third corner:
//   value(x,y) = V2 + floor((SX*G_x + SY*G_y + 8)/16),
//   SX = 16x+8-X2, SY = 16y+8-Y2.
std::optional<Triangle> derive_triangle(const TriangleSource& source,
                                        const RenderState& state);
std::vector<std::array<ScreenVertex, 3>> clip_project_triangle(
    const std::array<ClipVertex, 3>& vertices);
void validate_triangle(const Triangle& triangle);
bool covered(const Triangle& triangle, int x, int y);
Point texture_coordinates(const Triangle& triangle, int x, int y); // Signed Q16.
std::vector<Point> line_pixels(Point a, Point b);
Bounds primitive_bounds(const Primitive& primitive);
TileBins bin_primitives(const std::vector<Primitive>& primitives);

struct Pass {
    int target = 1;
    LoadOp color_load = LoadOp::Clear;
    LoadOp depth_load = LoadOp::Clear;
    StoreOp depth_store = StoreOp::Store;
    // Tiles without primitives keep their attachment contents (no clear,
    // load or store). Requires valid target color, like a color LOAD.
    bool skip_empty_tiles = false;
    std::uint16_t clear_color = 0;
    std::uint32_t clear_depth = depth_max;
    std::vector<Primitive> primitives;
};

struct Statistics {
    std::uint64_t tile_references = 0;
    std::uint64_t tiles_processed = 0;
    std::uint64_t candidates = 0;
    std::uint64_t covered_fragments = 0;
    std::uint64_t depth_rejected = 0;
    std::uint64_t keyed_rejected = 0;
    std::uint64_t texture_samples = 0;
    std::uint64_t color_writes = 0;
    std::uint64_t depth_writes = 0;
    // Clock counts for the selected rendering block model. SDRAM, record
    // fetch, host transport, and display timing are not included.
    std::uint64_t hardware_cycles = 0;
    std::uint64_t hardware_stalls = 0;
    std::uint64_t hardware_setup_cycles = 0;
    std::uint64_t hardware_forwarded_reads = 0;
    std::uint64_t hardware_perspective_cycles = 0;
    std::uint64_t hardware_texture_cycles = 0;
    std::uint64_t hardware_texture_hits = 0;
    std::uint64_t hardware_texture_misses = 0;
    std::uint64_t hardware_texture_refill_words = 0;
    // Most recent modeled copy; kept separate from last-pass raster counters.
    std::uint64_t hardware_copy_cycles = 0;
    std::uint64_t hardware_copy_words = 0;
};

// Synchronous logical reference. The provisional binary transport is not modeled.
class Renderer {
public:
    Renderer();
    void reset();
    void render(const Pass& pass, RenderMode mode = RenderMode::Tiled);
    void copy_rect(int source, int target, Point source_origin, Point destination_origin,
                   int width, int height, RenderMode mode = RenderMode::Tiled);
    void copy_image(const Image& source, int target, Point source_origin,
                    Point destination_origin, int width, int height,
                    RenderMode mode = RenderMode::Tiled);
    void queue_present(int target);
    void vertical_blank();
    void abort();
    int front_id() const { return front_; }
    int back_id() const { return 1 - front_; }
    bool presentation_pending() const { return pending_.has_value(); }
    bool color_valid(int id) const;
    bool depth_valid() const { return depth_valid_; }
    const std::vector<std::uint16_t>& color(int id) const;
    const std::vector<std::uint16_t>& front_color() const { return color(front_); }
    const std::vector<std::uint32_t>& depth() const { return depth_; }
    const Statistics& statistics() const { return statistics_; }
private:
    std::array<std::vector<std::uint16_t>, 2> color_;
    std::vector<std::uint32_t> depth_;
    std::array<bool, 2> color_valid_{{true, true}};
    bool depth_valid_ = true;
    int front_ = 0;
    std::optional<int> pending_;
    Statistics statistics_{};
    void require_writable(int target) const;
};

} // namespace nano_gpu
