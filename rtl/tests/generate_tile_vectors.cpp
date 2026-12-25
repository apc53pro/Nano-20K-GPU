// Generate independent pixel expectations with the canonical monolithic SRR.
// Also generate setup expectations (window, edges, planes, rejected formats).
// The RTL receives only packed draw records and texture-interface data;
// no software hardware-block renderer participates in the comparison.
#include "nano_gpu/reference.hpp"
#include "nano_gpu/hw/protocol.hpp"

#include <algorithm>
#include <array>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <limits>
#include <optional>
#include <stdexcept>
#include <utility>
#include <vector>

using namespace nano_gpu;

namespace {
struct Draw {
    std::vector<std::uint8_t> record;
    std::vector<Primitive> drawn;
};
struct TestCase {
    Point tile;
    Pass pass;                 // Encoded one record per primitive, or
    std::vector<Draw> draws{}; // records with the primitives they draw.
};

const std::optional<hw::TextureDescriptor> texture_descriptor{{hw::heap_base, 8, 8, 16}};

// Random triangles and strips around a tile: every shade, both windings,
// slivers, zero areas, scissors and mixed depth state.
class RecordSource {
public:
    explicit RecordSource(std::uint64_t seed, std::shared_ptr<Image> image) : state_(seed), image_(std::move(image)) {}
    std::uint32_t next(std::uint32_t bound) {
        state_ = state_ * 6364136223846793005ull + 1442695040888963407ull;
        return static_cast<std::uint32_t>((state_ >> 33) % bound);
    }
    struct Result {
        std::vector<std::uint8_t> record;
        std::vector<TriangleSource> parts;
        RenderState state;
    };
    Result make(Point tile) {
        for (;;) {
            hw::TriangleStrip strip;
            const auto shape = next(8);
            const int reach = shape < 2 ? 12000 : (shape < 5 ? 700 : 90);
            const auto near = [&](int origin, int limit) {
                return std::clamp(16 * origin + 256 + static_cast<int>(next(2 * reach + 1)) - reach, 0, limit);
            };
            for (auto& p : strip.points) p = {near(tile.x, maximum_point), near(tile.y, maximum_point)};
            if (shape == 4) strip.points[2] = {std::min(maximum_point, strip.points[1].x + 3),
                                               std::min(maximum_point, strip.points[1].y + 2)};
            if (next(24) == 0) strip.points[1] = strip.points[0];
            for (auto& z : strip.depth) z = (next(65536) << 16) | next(65536);
            for (auto& color : strip.colors) color = random_color();
            for (auto& amount : strip.added) amount = static_cast<std::uint8_t>(next(256));
            strip.cull_negative = next(4) == 0;
            Result result;
            auto& state = result.state;
            if (next(4) == 0) {
                const int x = tile.x + static_cast<int>(next(20)), y = tile.y + static_cast<int>(next(20));
                state.scissor = {x, y, std::min(640, x + 1 + static_cast<int>(next(40))),
                                 std::min(480, y + static_cast<int>(next(40)))};
            }
            state.color = random_color();
            state.shade = static_cast<ShadeMode>(next(5));
            state.depth_func = static_cast<DepthFunc>(next(3));
            state.color_write = next(8) != 0; state.depth_test = next(5) != 0; state.depth_write = next(5) != 0;
            if (next(2)) blend(state);
            if (next(2)) state.added_color = random_color();
            const bool textured = state.shade != ShadeMode::Flat && state.shade != ShadeMode::Gouraud;
            bool pair = next(3) == 0;
            if (textured) {
                state.texture = image_;
                state.address_u = next(2) ? AddressMode::Repeat : AddressMode::Clamp;
                state.address_v = next(2) ? AddressMode::Repeat : AddressMode::Clamp;
                if (next(2)) state.color_key = 0;
                std::array<ScreenVertex, 3> corners{};
                for (unsigned k = 0; k < 3; ++k) {
                    auto& p = strip.points[k]; p = {std::min(p.x, 10240), std::min(p.y, 7680)};
                    corners[k].x = p.x / 16.0L; corners[k].y = p.y / 16.0L;
                    corners[k].depth = (300 + next(300)) / 1000.0L; corners[k].w = 10.0L / (10 + next(5));
                    corners[k].u = static_cast<int>(next(40)) - 16; corners[k].v = static_cast<int>(next(40)) - 16;
                }
                auto unclipped = state; unclipped.scissor = Bounds{};
                std::optional<Triangle> triangle;
                try { triangle = setup_triangle(corners, unclipped); }
                catch (const std::overflow_error&) {} // A sliver too steep for plane words.
                if (!triangle) continue;
                strip.depth_plane = triangle->source.depth_plane;
                strip.q = triangle->source.q; strip.u = triangle->source.u; strip.v = triangle->source.v;
                // The parallelogram's fourth corner keeps the same planes in range.
                const auto& p = strip.points;
                strip.points[3] = {p[1].x + p[2].x - p[0].x, p[1].y + p[2].y - p[0].y};
                pair = pair && std::min(p[3].x, p[3].y) >= 0 && std::max(p[3].x, p[3].y) <= maximum_point;
            }
            const auto texture = textured ? texture_descriptor : std::nullopt;
            const auto halves = hw::split_strip(strip);
            if (pair) {
                result.record = hw::encode_strip(strip, state, texture);
                result.parts = {halves[0], halves[1]};
            } else {
                result.record = hw::encode_triangle(halves[0], state, texture);
                result.parts = {halves[0]};
            }
            return result;
        }
    }
    void blend(RenderState& state) {
        state.blend = static_cast<Blend>(next(4)); state.opacity = next(opacity_max + 1);
    }
    // A rectangle, line or sprite near the tile, usually blended.
    Primitive flat(Point tile) {
        auto state = overlay_state(random_color());
        blend(state);
        state.depth_test = next(2); state.depth_write = next(2); state.depth_func = static_cast<DepthFunc>(next(3));
        const std::uint32_t depth = next(1u << 24);
        const int x = tile.x + static_cast<int>(next(30)), y = tile.y + static_cast<int>(next(30));
        switch (next(3)) {
        case 0: return Rect{{x - static_cast<int>(next(30)), y - static_cast<int>(next(30)), x + 1, y + 1}, state, depth};
        case 1: return Line{{x, y}, {tile.x + static_cast<int>(next(32)), tile.y + static_cast<int>(next(32))}, state, depth};
        default:
            state.texture = image_;
            if (next(2)) state.color_key = 0;
            if (next(2)) state.shade = ShadeMode::TextureFlatModulate;
            return Sprite{{x, y, x + 8, y + 8}, 0, 0, state, depth};
        }
    }
private:
    Color random_color() {
        return {static_cast<std::uint8_t>(next(256)), static_cast<std::uint8_t>(next(256)), static_cast<std::uint8_t>(next(256))};
    }
    std::uint64_t state_;
    std::shared_ptr<Image> image_;
};

// Setup vectors: for each record its tile, words and either "malformed" or,
// per triangle, the clipped window, edges in corner order and the planes.
void generate_setup(const char* path, unsigned count, const std::shared_ptr<Image>& image) {
    RecordSource source(77, image);
    std::ofstream output;
    output.exceptions(std::ios::failbit | std::ios::badbit);
    output.open(path);
    output << count << '\n';
    unsigned malformed = 0;
    for (unsigned index = 0; index < count; ++index) {
        const Point tile{static_cast<int>(source.next(20)) * 32, static_cast<int>(source.next(15)) * 32};
        auto made = source.make(tile);
        std::vector<std::uint32_t> words(made.record.size() / 4);
        for (std::size_t i = 0; i < words.size(); ++i) words[i] = hw::read_u32(made.record, 4 * i);
        if (index % 4 == 1) {
            // Damage the format itself; the reference decides what is malformed.
            const bool scissor = words[0] >> 29 & 1u, textured = words[0] >> 27 & 1u, key = words[0] >> 28 & 1u;
            const std::size_t points = 1 + (scissor ? 2 : 0) + (textured ? 1 : 0) + (key ? 1 : 0);
            const bool effects = words[points + 1] >> 31;
            const std::size_t effect = points + (words[0] >> 26 & 1u ? 4 : 3);
            switch (source.next(7)) {
            case 0: case 1: words[0] ^= 1u << (24 + source.next(8)); break;
            case 2: if (words.size() > 3) words.pop_back(); else words.push_back(0); break;
            case 3: words.push_back(source.next(1u << 30)); break;
            case 4: words[points + 2] |= 1u << (source.next(2) ? 14 + source.next(2) : 30 + source.next(2)); break;
            case 5: if (effects) words[effect] |= source.next(2) ? 1u << 31 : 17u << 24; else words[points + 1] |= 1u << 31; break;
            default:
                if (scissor) words[1 + source.next(2)] |= 1u << (source.next(2) ? 10 + source.next(6) : 25 + source.next(7));
                else if (textured) words[1] |= 1u << 31;
                else words[points + 1] |= 3u << 14;
            }
            std::vector<std::uint8_t> bytes(4 * words.size());
            for (std::size_t i = 0; i < words.size(); ++i) hw::write_u32(bytes, 4 * i, words[i]);
            bool rejected = false;
            try { (void)hw::decode_record(bytes); } catch (const std::exception&) { rejected = true; }
            if (rejected && words.size() <= hw::maximum_record_words) {
                ++malformed;
                output << tile.x / 32 << ' ' << tile.y / 32 << ' ' << words.size() << " 1 0 0 0 0 0\n" << std::hex;
                for (const auto word : words) output << word << ' ';
                output << std::dec << '\n';
                continue;
            }
            for (std::size_t i = 0; i < made.record.size() / 4; ++i) {
                words.resize(made.record.size() / 4); words[i] = hw::read_u32(made.record, 4 * i);
            }
        }
        const unsigned header = words[0];
        const unsigned present = (header >> 31 & 1u ? 1u : 0u) | (header >> 30 & 1u ? 14u : 0u) | (header >> 27 & 1u ? 112u : 0u) |
            (adds_color(made.state) ? 128u : 0u);
        // Blend, opacity and the added color that applies.
        const bool effects = made.state.color_write && (made.state.blend != Blend::Replace || adds_color(made.state));
        const auto added = adds_color(made.state) ? made.state.added_color : Color{0, 0, 0};
        output << tile.x / 32 << ' ' << tile.y / 32 << ' ' << words.size() << " 0 " << made.parts.size() << ' ' << present << ' '
               << (effects ? static_cast<unsigned>(made.state.blend) : 0u) << ' ' << (effects ? made.state.opacity : opacity_max) << ' '
               << (added.r | added.g << 8 | added.b << 16) << '\n' << std::hex;
        for (const auto word : words) output << word << ' ';
        output << std::dec << '\n';
        for (std::size_t part = 0; part < made.parts.size(); ++part) {
            const auto& triangle_source = made.parts[part];
            auto state = made.state;
            state.scissor = intersect(state.scissor, {tile.x, tile.y, tile.x + 32, tile.y + 32});
            const auto triangle = derive_triangle(triangle_source, state);
            const Bounds window = triangle ? triangle->bounds : Bounds{0, 0, 0, 0};
            // The strip lists its corners in order; edges follow that order.
            auto corners = triangle_source.points;
            if (part == 1) corners = {corners[0], corners[2], corners[1]};
            const auto cross = static_cast<std::int64_t>(corners[1].x - corners[0].x) * (corners[2].y - corners[0].y) -
                               static_cast<std::int64_t>(corners[1].y - corners[0].y) * (corners[2].x - corners[0].x);
            const int sign = cross < 0 ? -1 : 1;
            unsigned covered = 0;
            if (triangle) for (int y = window.y0; y < window.y1; ++y) for (int x = window.x0; x < window.x1; ++x) {
                bool inside = true;
                for (const auto& edge : triangle->edges) {
                    const auto value = static_cast<std::int64_t>(edge.a) * (16 * x + 8) +
                                       static_cast<std::int64_t>(edge.b) * (16 * y + 8) + edge.c;
                    inside = inside && (value > 0 || (value == 0 && edge.inclusive));
                }
                covered += inside;
            }
            output << (triangle ? (covered ? 2 : 1) : 0) << ' ' << window.x0 << ' ' << window.x1 << ' ' << window.y0 << ' ' << window.y1;
            for (unsigned k = 0; k < 3; ++k) {
                const auto from = corners[k], to = corners[(k + 1) % 3];
                const std::int64_t a = sign * (from.y - to.y), b = sign * (to.x - from.x);
                output << ' ' << a << ' ' << b << ' '
                       << a * (16 * window.x0 + 8 - from.x) + b * (16 * window.y0 + 8 - from.y);
            }
            output << std::hex;
            const Triangle none{};
            const auto& t = triangle ? *triangle : none;
            for (const auto* plane : {&t.z, &t.r, &t.g, &t.b, &t.q, &t.u, &t.v, &t.added})
                output << ' ' << static_cast<std::uint64_t>(plane->seed) << ' ' << static_cast<std::uint64_t>(plane->step_x)
                       << ' ' << static_cast<std::uint64_t>(plane->step_y);
            output << std::dec << '\n';
        }
    }
    output.close();
    std::cout << count << " setup records, " << malformed << " malformed\n";
}

void generate(const char* path, const char* setup_path) {
    auto texture = std::make_shared<Image>(8, 8, 16);
    for (int y = 0; y < 8; ++y) {
        for (int x = 0; x < 8; ++x) {
            texture->at(x, y) = (x + 2 * y) % 7 == 0 ? 0 :
                static_cast<std::uint16_t>(0x421 + 0x181 * x + 0x423 * y);
        }
    }
    std::vector<TestCase> cases;
    for (int mode = 0; mode < 5; ++mode) {
        for (int origin : {0, 32}) {
            Pass pass;
            pass.clear_color = 0x1342;
            pass.clear_depth = 0xabcdef;
            RenderState state;
            state.shade = static_cast<ShadeMode>(mode);
            state.color = {180, 90, 220};
            state.depth_func = DepthFunc::LessEqual;
            state.address_u = AddressMode::Repeat;
            state.address_v = AddressMode::Clamp;
            if (mode >= 2) {
                state.texture = texture;
                state.color_key = 0;
            }
            const std::array<ScreenVertex, 3> vertices{{
                {4, 3, 0.25L, 1, -1.25L, 0.5L, 240, 20, 80},
                {70, 8, 0.65L, 2, 15.75L, -2, 20, 240, 80},
                {10, 70, 0.45L, 4, -1, 16.75L, 80, 20, 240}}};
            const auto triangle = setup_triangle(vertices, state);
            if (!triangle) throw std::runtime_error("oracle triangle setup failed");
            pass.primitives.emplace_back(*triangle);
            cases.push_back({{origin, origin}, std::move(pass)});
        }
    }
    for (auto mode : {DepthFunc::Less, DepthFunc::LessEqual, DepthFunc::Always}) {
        Pass pass;
        pass.clear_color = 0x4321;
        pass.clear_depth = 0x654321;
        auto state = overlay_state({251, 37, 149});
        state.depth_test = true;
        state.depth_write = true;
        state.depth_func = mode;
        pass.primitives.emplace_back(Rect{{-3, -2, 37, 34}, state, 0x654321});
        state.color = {13, 247, 52};
        pass.primitives.emplace_back(Rect{{7, 9, 22, 24}, state, 0x123456});
        cases.push_back({{0, 0}, std::move(pass)});
    }
    for (bool reverse : {false, true}) {
        for (int slope = 0; slope < 4; ++slope) {
            Pass pass;
            pass.clear_color = 0x5555;
            pass.clear_depth = 0xffffff;
            auto state = overlay_state({221, 53, 173});
            state.scissor = {3, 2, 60, 60};
            Point a{0, 0}, b{63, 31};
            if (slope == 1) { a = {0, 63}; b = {31, 0}; }
            if (slope == 2) { a = {31, 0}; b = {0, 63}; }
            if (slope == 3) { a = {20, 0}; b = {20, 63}; }
            if (reverse) std::swap(a, b);
            pass.primitives.emplace_back(Line{a, b, state, 0});
            cases.push_back({{0, 0}, std::move(pass)});
        }
    }
    for (int origin : {0, 32}) {
        for (bool key : {false, true}) {
            Pass pass;
            pass.clear_color = 0x6b4d;
            pass.clear_depth = 0xfedcba;
            auto state = overlay_state();
            state.texture = texture;
            if (key) state.color_key = 0;
            state.depth_test = true;
            state.depth_write = true;
            const int x = origin - 2, y = origin - 1;
            pass.primitives.emplace_back(Sprite{{x, y, x + 8, y + 8}, 0, 0, state, 0x987654});
            cases.push_back({{origin, origin}, std::move(pass)});
        }
    }

    // Exercise both coordinate axes above their half-range in the last tile.
    // This catches accidental signed truncation at X=512 or Y=256, while all
    // triangle coefficients still come from the independent CPU setup path.
    for (int mode = 0; mode < 5; ++mode) {
        for (const auto tile : {Point{576, 416}, Point{608, 448}}) {
            Pass pass; pass.clear_color = 0x2953; pass.clear_depth = 0xcdef01;
            RenderState state;
            state.shade = static_cast<ShadeMode>(mode);
            state.color = {201, 67, 159};
            state.depth_func = DepthFunc::LessEqual;
            state.address_u = AddressMode::Repeat;
            state.address_v = AddressMode::Clamp;
            if (mode >= 2) { state.texture = texture; state.color_key = 0; }
            const std::array<ScreenVertex, 3> vertices{{
                {580, 418, 0.21L, 1, -1.25L, 0.5L, 240, 20, 80},
                {640, 425, 0.65L, 2, 15.75L, -2, 20, 240, 80},
                {602, 480, 0.45L, 4, -1, 16.75L, 80, 20, 240}}};
            const auto triangle = setup_triangle(vertices, state);
            if (!triangle) throw std::runtime_error("high-viewport triangle setup failed");
            pass.primitives.emplace_back(*triangle);
            cases.push_back({tile, std::move(pass)});
        }
    }

    const auto int_min = std::numeric_limits<std::int32_t>::min();
    const auto int_max = std::numeric_limits<std::int32_t>::max();
    const Bounds huge{int_min, int_min, int_max, int_max};
    const auto append = [&](Point tile, Primitive primitive) {
        Pass pass; pass.clear_color = 0x294b; pass.clear_depth = 0xbadcfe;
        pass.primitives.emplace_back(std::move(primitive));
        cases.push_back({tile, std::move(pass)});
    };
    // Bounds and scissors are signed32 input fields even though every retained
    // nonempty raster window is bounded by the 640x480 viewport. Keep empty
    // extreme/inverted fields in the stream so saturation cannot invent work.
    for (const auto tile : {Point{0, 0}, Point{608, 448}}) {
        const std::vector<std::pair<Bounds, Bounds>> windows{
            {huge, huge},
            {{int_min, int_min, tile.x + 5, tile.y + 7}, huge},
            {{tile.x + 31, tile.y + 31, int_max, int_max}, huge},
            {{tile.x - 5, tile.y - 5, tile.x + 33, tile.y + 33},
             {tile.x + 7, tile.y + 11, int_max, int_max}},
            {huge, {tile.x + 31, tile.y + 31, int_max, int_max}},
            {{int_max, int_min, int_max, int_max}, huge},
            {{int_min, int_max, int_max, int_max}, huge},
            {{int_max, int_max, int_min, int_min}, huge},
            {huge, {int_max, int_min, int_max, int_max}},
            {{int_min, int_min, -1, -1}, huge},
            {{641, 481, int_max, int_max}, huge},
            {huge, {int_min, int_min, -1, -1}},
            {huge, {int_max, int_max, int_min, int_min}},
        };
        for (const auto& window : windows) {
            auto state = overlay_state({211, 39, 147});
            state.scissor = window.second; state.depth_write = true;
            append(tile, Rect{window.first, state, 0x123456});
        }
    }
    for (const auto& endpoints : {
            std::pair<Point, Point>{{579, 415}, {639, 479}},
            {{639, 417}, {579, 479}}, {{639, 479}, {608, 448}},
            {{639, 448}, {639, 479}}, {{608, 479}, {639, 479}},
            {{639, 479}, {639, 479}}}) {
        auto state = overlay_state({37, 211, 89});
        state.scissor = huge; state.depth_write = true;
        append({608, 448}, Line{endpoints.first, endpoints.second, state, 0x765432});
    }
    for (bool key : {false, true}) {
        const std::vector<std::pair<Point, Bounds>> sprite_windows{
            {{0, 0}, {-4, -3, 4, 5}},
            {{608, 448}, {636, 476, 644, 484}},
            {{608, 448}, {639, 479, 643, 483}},
            {{608, 448}, {608, 448, 612, 452}},
            {{0, 0}, {int_min, int_min, int_min + 8, int_min + 8}},
            {{608, 448}, {int_max - 8, int_max - 8, int_max, int_max}},
            {{0, 0}, {int_min, int_max, int_max, int_min}},
            {{608, 448}, {int_max, int_min, int_min, int_max}},
        };
        for (const auto& window : sprite_windows) {
            auto state = overlay_state();
            state.texture = texture; state.scissor = huge;
            state.depth_test = true; state.depth_write = true;
            if (key) state.color_key = 0;
            append(window.first, Sprite{window.second, 0, 0, state, 0x345678});
        }
    }

    // Every blend, opacity and pixel parity over a stored gradient.
    for (int mode = 1; mode < 4; ++mode) {
        TestCase test{{32, 32}, {}};
        test.pass.clear_color = 0x7bef;
        for (int y = 0; y < 32; ++y) for (int x = 0; x < 32; x += 4) {
            auto state = overlay_state({static_cast<std::uint8_t>(8 * y), static_cast<std::uint8_t>(32 * (x / 4)), static_cast<std::uint8_t>(255 - 7 * y)});
            test.pass.primitives.emplace_back(Rect{{32 + x, 32 + y, 36 + x, 33 + y}, state, 0});
        }
        for (int step = 0; step <= 16; ++step) {
            auto state = overlay_state({static_cast<std::uint8_t>(15 * step), 200, static_cast<std::uint8_t>(255 - 15 * step)});
            state.blend = static_cast<Blend>(mode); state.opacity = static_cast<unsigned>(step);
            test.pass.primitives.emplace_back(Rect{{31 + step, 32 + step, 47 + step, 34 + step}, state, 0});
        }
        cases.push_back(std::move(test));
    }
    RecordSource source(5, texture);
    for (unsigned index = 0; index < 300; ++index) {
        const Point tile{static_cast<int>(source.next(20)) * 32, static_cast<int>(source.next(15)) * 32};
        TestCase test{tile, {}};
        test.pass.clear_color = 0x1caf; test.pass.clear_depth = 0xa00000;
        for (unsigned i = 0; i < 5; ++i) {
            if (source.next(3) == 0) {
                auto primitive = source.flat(tile);
                const bool sprite = std::holds_alternative<Sprite>(primitive);
                test.draws.push_back({hw::encode_record(primitive, sprite ? texture_descriptor : std::nullopt), {primitive}});
                test.pass.primitives.push_back(std::move(primitive));
                continue;
            }
            auto made = source.make(tile);
            Draw draw{std::move(made.record), {}};
            for (const auto& part : made.parts)
                if (auto triangle = derive_triangle(part, made.state)) draw.drawn.emplace_back(*triangle);
            for (const auto& primitive : draw.drawn) test.pass.primitives.push_back(primitive);
            test.draws.push_back(std::move(draw));
        }
        cases.push_back(std::move(test));
    }
    generate_setup(setup_path, 6000, texture);

    std::ofstream output;
    output.exceptions(std::ios::failbit | std::ios::badbit);
    output.open(path);
    output << cases.size() << '\n';
    for (const auto& test : cases) {
        Renderer oracle;
        oracle.render(test.pass, RenderMode::Monolithic);
        output << std::dec << test.tile.x << ' ' << test.tile.y << ' '
               << std::hex << test.pass.clear_color << ' ' << test.pass.clear_depth
               << ' ' << std::dec << (test.draws.empty() ? test.pass.primitives.size() : test.draws.size()) << '\n';
        for (int y = 0; y < 8; ++y) {
            for (int x = 0; x < 8; ++x) output << std::hex << texture->at(x, y) << ' ';
        }
        output << '\n';
        const auto put_record = [&](const std::vector<std::uint8_t>& record) {
            output << std::dec << record.size() / 4 << ' ' << std::hex;
            for (std::size_t word = 0; word < record.size() / 4; ++word) output << hw::read_u32(record, 4 * word) << ' ';
            output << '\n';
        };
        for (const auto& draw : test.draws) put_record(draw.record);
        if (test.draws.empty()) for (const auto& primitive : test.pass.primitives) {
            const bool has_texture = std::visit([](const auto& item) {
                return static_cast<bool>(item.state.texture);
            }, primitive);
            put_record(hw::encode_record(primitive, has_texture ? texture_descriptor : std::nullopt));
        }
        for (int y = 0; y < 32; ++y) {
            for (int x = 0; x < 32; ++x) {
                const int index = (test.tile.y + y) * screen_width + test.tile.x + x;
                output << std::hex << oracle.color(test.pass.target)[index] << ' '
                       << oracle.depth()[index] << ' ';
            }
        }
        output << '\n';
    }
    output.close();
    std::cout << cases.size() << " canonical oracle tile cases\n";
}
} // namespace

int main(int argc, char** argv) {
    if (argc != 3) {
        std::cerr << "usage: generate-tile-vectors TILES SETUPS\n";
        return 2;
    }
    try {
        generate(argv[1], argv[2]);
    } catch (const std::exception& error) {
        std::cerr << "generate-tile-vectors: " << error.what() << '\n';
        return 1;
    }
}
