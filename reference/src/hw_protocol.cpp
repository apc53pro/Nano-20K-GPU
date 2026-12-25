#include "nano_gpu/hw/protocol.hpp"

#include <algorithm>
#include <limits>
#include <stdexcept>
#include <type_traits>
#include <unordered_map>

namespace nano_gpu::hw {
namespace {

constexpr std::uint32_t upload_overlap_bit = 0x80000000u;

void require_size(const std::vector<std::uint8_t>& bytes, std::size_t size) {
    if (bytes.size() != size) throw std::invalid_argument("incorrect packed structure size");
}
void require_field(const std::vector<std::uint8_t>& bytes, std::size_t offset, std::size_t size) {
    if (offset > bytes.size() || size > bytes.size() - offset)
        throw std::out_of_range("packed field exceeds byte buffer");
}
bool known_opcode(Opcode opcode) {
    const auto code = static_cast<unsigned>(opcode);
    return code >= static_cast<unsigned>(Opcode::GetCaps) && code <= static_cast<unsigned>(Opcode::ReadMemory);
}
bool power_of_two(std::uint32_t value) { return value != 0 && (value & (value - 1)) == 0; }
void require_texture(const TextureDescriptor& texture) {
    texture_extent(texture);
    if (!power_of_two(texture.width) || !power_of_two(texture.height))
        throw std::invalid_argument("bound texture dimensions must be powers of two");
}
void put_texture(std::vector<std::uint8_t>& bytes, std::size_t at, const TextureDescriptor& texture) {
    write_u32(bytes, at, texture.base); write_u32(bytes, at + 4, texture.width);
    write_u32(bytes, at + 8, texture.height); write_u32(bytes, at + 12, texture.pitch_bytes);
}
TextureDescriptor get_texture(const std::vector<std::uint8_t>& bytes, std::size_t at) {
    return {read_u32(bytes, at), read_u32(bytes, at + 4),
            read_u32(bytes, at + 8), read_u32(bytes, at + 12)};
}
void validate_state_fields(const RenderState& state) {
    if (static_cast<unsigned>(state.shade) > static_cast<unsigned>(ShadeMode::TextureGouraudModulate) ||
        static_cast<unsigned>(state.depth_func) > static_cast<unsigned>(DepthFunc::Always) ||
        static_cast<unsigned>(state.address_u) > static_cast<unsigned>(AddressMode::Repeat) ||
        static_cast<unsigned>(state.address_v) > static_cast<unsigned>(AddressMode::Repeat) ||
        static_cast<unsigned>(state.blend) > static_cast<unsigned>(Blend::Darken) || state.opacity > opacity_max)
        throw std::invalid_argument("unsupported packed render state");
}
bool needs_texture(const Primitive& primitive) {
    return std::visit([](const auto& item) {
        using T = std::decay_t<decltype(item)>;
        if constexpr (std::is_same_v<T, Sprite>) return true;
        else if constexpr (std::is_same_v<T, Triangle>)
            return static_cast<unsigned>(item.state.shade) >= static_cast<unsigned>(ShadeMode::TextureReplace) &&
                   (item.state.color_write || item.state.color_key.has_value());
        else return false;
    }, primitive);
}
void validate_primitive(const Primitive& primitive) {
    std::visit([&](const auto& item) {
        using T = std::decay_t<decltype(item)>;
        validate_state_fields(item.state);
        if constexpr (std::is_same_v<T, Triangle>) validate_triangle(item);
        else {
            // This encoder is CPU code. Validate inputs without instantiating
            // a clocked C++ GPU walker, so the RTL host/oracle binary need not
            // link any C++ device implementation.
            if (item.depth > depth_max) throw std::invalid_argument("2D constant depth exceeds D24");
            if constexpr (std::is_same_v<T, Sprite>) {
                if ((item.state.shade != ShadeMode::Flat && item.state.shade != ShadeMode::TextureReplace &&
                     item.state.shade != ShadeMode::TextureFlatModulate) ||
                    !item.state.texture || !item.state.texture->texture_compatible())
                    throw std::invalid_argument("sprite requires a flat tint or none and a compatible texture");
                if (item.source_x < 0 || item.source_y < 0)
                    throw std::invalid_argument("negative sprite source origin");
                const auto width = static_cast<std::int64_t>(item.bounds.x1) - item.bounds.x0;
                const auto height = static_cast<std::int64_t>(item.bounds.y1) - item.bounds.y0;
                if (!item.bounds.empty() &&
                    (static_cast<std::int64_t>(item.source_x) + width > item.state.texture->width() ||
                     static_cast<std::int64_t>(item.source_y) + height > item.state.texture->height()))
                    throw std::invalid_argument("sprite source rectangle exceeds texture");
            } else {
                if (item.state.shade != ShadeMode::Flat || item.state.color_key)
                    throw std::invalid_argument("rectangle/line requires flat unkeyed color");
                if constexpr (std::is_same_v<T, Line>) {
                    if (!Bounds{}.contains(item.a.x, item.a.y) || !Bounds{}.contains(item.b.x, item.b.y))
                        throw std::invalid_argument("line endpoints must be viewport-clipped");
                }
            }
        }
    }, primitive);
}
void validate_pass(const PassDescriptor& descriptor) {
    if (descriptor.target < 0 || descriptor.target > 1 || descriptor.clear_depth > depth_max ||
        (descriptor.color_load != LoadOp::Load && descriptor.color_load != LoadOp::Clear) ||
        (descriptor.depth_load != LoadOp::Load && descriptor.depth_load != LoadOp::Clear) ||
        (descriptor.depth_store != StoreOp::Store && descriptor.depth_store != StoreOp::Discard))
        throw std::invalid_argument("invalid packed pass state");
    validate_heap_range(descriptor.tile_table_address, tile_count * tile_entry_bytes);
}

class HeapBuilder {
public:
    explicit HeapBuilder(std::uint32_t base_address = heap_base) : base(base_address) {
        if (base < heap_base || base > memory_bytes || (base & 3u) != 0)
            throw std::invalid_argument("compiled heap has invalid base");
    }
    std::uint32_t allocate(std::uint64_t size) {
        if (size == 0 || (size & 3u) != 0 || size > memory_bytes - base ||
            bytes.size() > memory_bytes - base - size)
            throw std::invalid_argument("compiled pass exceeds the shared GPU heap");
        const auto address = base + static_cast<std::uint32_t>(bytes.size());
        bytes.resize(bytes.size() + static_cast<std::size_t>(size), 0);
        return address;
    }
    void put(std::uint32_t address, const std::vector<std::uint8_t>& source) {
        const auto offset = static_cast<std::size_t>(address - base);
        require_field(bytes, offset, source.size());
        std::copy(source.begin(), source.end(), bytes.begin() + static_cast<std::ptrdiff_t>(offset));
    }
    std::uint32_t base;
    std::vector<std::uint8_t> bytes;
};

} // namespace

std::uint16_t read_u16(const std::vector<std::uint8_t>& bytes, std::size_t offset) {
    require_field(bytes, offset, 2);
    return static_cast<std::uint16_t>(bytes[offset] | (static_cast<std::uint16_t>(bytes[offset + 1]) << 8));
}
std::uint32_t read_u32(const std::vector<std::uint8_t>& bytes, std::size_t offset) {
    require_field(bytes, offset, 4);
    std::uint32_t value = 0;
    for (unsigned i = 0; i < 4; ++i) value |= static_cast<std::uint32_t>(bytes[offset + i]) << (8 * i);
    return value;
}
std::int32_t read_i32(const std::vector<std::uint8_t>& bytes, std::size_t offset) {
    const auto value = read_u32(bytes, offset);
    if (value <= static_cast<std::uint32_t>(std::numeric_limits<std::int32_t>::max()))
        return static_cast<std::int32_t>(value);
    return -1 - static_cast<std::int32_t>(~value);
}
std::int64_t read_i64(const std::vector<std::uint8_t>& bytes, std::size_t offset) {
    require_field(bytes, offset, 8);
    const auto value = static_cast<std::uint64_t>(read_u32(bytes, offset)) |
                       (static_cast<std::uint64_t>(read_u32(bytes, offset + 4)) << 32);
    if (value <= static_cast<std::uint64_t>(std::numeric_limits<std::int64_t>::max()))
        return static_cast<std::int64_t>(value);
    return -1 - static_cast<std::int64_t>(~value);
}
void write_u16(std::vector<std::uint8_t>& bytes, std::size_t offset, std::uint16_t value) {
    require_field(bytes, offset, 2);
    bytes[offset] = static_cast<std::uint8_t>(value);
    bytes[offset + 1] = static_cast<std::uint8_t>(value >> 8);
}
void write_u32(std::vector<std::uint8_t>& bytes, std::size_t offset, std::uint32_t value) {
    require_field(bytes, offset, 4);
    for (unsigned i = 0; i < 4; ++i) bytes[offset + i] = static_cast<std::uint8_t>(value >> (8 * i));
}
void write_i32(std::vector<std::uint8_t>& bytes, std::size_t offset, std::int32_t value) {
    write_u32(bytes, offset, static_cast<std::uint32_t>(value));
}
void write_i64(std::vector<std::uint8_t>& bytes, std::size_t offset, std::int64_t value) {
    const auto bits = static_cast<std::uint64_t>(value);
    write_u32(bytes, offset, static_cast<std::uint32_t>(bits));
    write_u32(bytes, offset + 4, static_cast<std::uint32_t>(bits >> 32));
}

void validate_heap_range(std::uint32_t address, std::uint64_t length, unsigned alignment) {
    if (alignment == 0 || (alignment & (alignment - 1)) != 0 || address % alignment != 0 ||
        address < heap_base || address >= memory_bytes || length == 0 || length > memory_bytes ||
        static_cast<std::uint64_t>(address) + length > memory_bytes)
        throw std::invalid_argument("packed address is outside an aligned live heap extent");
}
std::uint32_t texture_extent(const TextureDescriptor& texture) {
    if (texture.width < 1 || texture.width > 1024 || texture.height < 1 || texture.height > 1024 ||
        texture.pitch_bytes < 2u * texture.width || (texture.pitch_bytes & 3u) != 0)
        throw std::invalid_argument("invalid packed image dimensions or pitch");
    const auto extent = static_cast<std::uint64_t>(texture.pitch_bytes) * texture.height;
    validate_heap_range(texture.base, extent);
    return static_cast<std::uint32_t>(extent);
}

std::vector<std::uint8_t> encode_packet(Opcode opcode, std::uint32_t sequence,
                                       const std::vector<std::uint8_t>& payload) {
    if (!known_opcode(opcode) || sequence == 0 || payload.size() > maximum_packet_payload)
        throw std::invalid_argument("invalid provisional NGPU packet");
    std::vector<std::uint8_t> result(packet_header_bytes + payload.size(), 0);
    result[0] = 'N'; result[1] = 'G'; result[2] = 'P'; result[3] = 'U';
    result[4] = protocol_major; result[5] = protocol_minor;
    write_u16(result, 6, static_cast<std::uint16_t>(opcode));
    write_u32(result, 8, static_cast<std::uint32_t>(payload.size()));
    write_u32(result, 12, sequence);
    std::copy(payload.begin(), payload.end(), result.begin() + packet_header_bytes);
    return result;
}

std::vector<std::uint8_t> encode_heap_upload(std::uint32_t address,
                                          const std::vector<std::uint8_t>& bytes, bool overlap) {
    if (bytes.empty() || bytes.size() > maximum_upload_decoded_bytes)
        throw std::invalid_argument("encoded heap upload decoded length");
    validate_heap_range(address, bytes.size(), 1);
    std::vector<std::uint8_t> payload(8, 0);
    write_u32(payload, 0, address);
    write_u32(payload, 4, static_cast<std::uint32_t>(bytes.size()) | (overlap ? upload_overlap_bit : 0u));
    for (std::size_t group = 0; group < bytes.size(); group += 16) {
        const auto descriptor = payload.size();
        payload.push_back(0);
        for (unsigned slot = 0; slot < 4 && group + 4 * slot < bytes.size(); ++slot) {
            const auto offset = group + 4 * slot;
            std::uint32_t word = 0;
            for (unsigned byte = 0; byte < 4 && offset + byte < bytes.size(); ++byte)
                word |= static_cast<std::uint32_t>(bytes[offset + byte]) << (8 * byte);
            const unsigned code = word == 0 ? 0 :
                ((word & 0xffffff00u) == ((word & 0x80u) ? 0xffffff00u : 0)) ? 1 :
                ((word & 0xffff0000u) == ((word & 0x8000u) ? 0xffff0000u : 0)) ? 2 : 3;
            payload[descriptor] |= static_cast<std::uint8_t>(code << (2 * slot));
            const unsigned count = code == 3 ? 4 : code;
            for (unsigned byte = 0; byte < count; ++byte)
                payload.push_back(static_cast<std::uint8_t>(word >> (8 * byte)));
        }
    }
    if (payload.size() > maximum_packet_payload)
        throw std::logic_error("encoded heap upload exceeds fixed packet storage");
    return payload;
}

HeapUpload decode_heap_upload(const std::vector<std::uint8_t>& payload) {
    if (payload.size() <= 8 || payload.size() > maximum_packet_payload)
        throw std::invalid_argument("encoded heap upload payload length");
    HeapUpload result;
    result.address = read_u32(payload, 0);
    result.overlap = (read_u32(payload, 4) & upload_overlap_bit) != 0;
    const auto length = read_u32(payload, 4) & ~upload_overlap_bit;
    if (length == 0 || length > maximum_upload_decoded_bytes)
        throw std::invalid_argument("encoded heap upload decoded length");
    validate_heap_range(result.address, length, 1);
    result.bytes.reserve(length);
    std::size_t cursor = 8;
    while (result.bytes.size() < length) {
        if (cursor == payload.size())
            throw std::invalid_argument("truncated heap upload descriptor");
        unsigned descriptor = payload[cursor++];
        for (unsigned slot = 0; slot < 4 && result.bytes.size() < length; ++slot) {
            const unsigned code = descriptor & 3u;
            descriptor >>= 2;
            const unsigned count = code == 3 ? 4 : code;
            if (count > payload.size() - cursor)
                throw std::invalid_argument("truncated heap upload word");
            std::uint32_t word = 0;
            for (unsigned byte = 0; byte < count; ++byte)
                word |= static_cast<std::uint32_t>(payload[cursor++]) << (8 * byte);
            if (code == 1 && (word & 0x80u)) word |= 0xffffff00u;
            if (code == 2 && (word & 0x8000u)) word |= 0xffff0000u;
            for (unsigned byte = 0; byte < 4 && result.bytes.size() < length; ++byte)
                result.bytes.push_back(static_cast<std::uint8_t>(word >> (8 * byte)));
        }
        if (result.bytes.size() == length && descriptor != 0)
            throw std::invalid_argument("nonzero unused heap upload codes");
    }
    if (cursor != payload.size())
        throw std::invalid_argument("trailing encoded heap upload bytes");
    return result;
}

std::uint32_t encode_reference(std::uint32_t address, std::size_t bytes) {
    if (bytes % 4 != 0 || bytes < 4 * minimum_record_words || bytes > maximum_record_bytes)
        throw std::invalid_argument("record length outside a tile reference");
    validate_heap_range(address, bytes);
    return address | (static_cast<std::uint32_t>(bytes / 4) << 24);
}
RecordReference decode_reference(std::uint32_t word) {
    const RecordReference result{word & 0x7fffffu, (word >> 24) & 31u};
    if ((word & 0xe0800000u) != 0 || result.words == 0)
        throw std::invalid_argument("invalid record reference");
    validate_heap_range(result.address, 4u * result.words);
    return result;
}

namespace {

// Which optional parts a record needs. Shared by its size and its contents.
struct Layout {
    unsigned kind = 0;      // Triangle, Rect, Line, Sprite.
    unsigned points = 0;
    bool textured = false, key_word = false, scissor = false, colors = false, depth = false,
         effects = false;
    unsigned words() const {
        const bool planes = textured && kind == 0;
        return 1 + (scissor ? 2 : 0) + (textured ? 1 : 0) + (key_word ? 1 : 0) + points + (effects ? 1 : 0) +
               (depth ? (kind != 0 ? 1 : (planes ? 3 : points)) : 0) + (colors ? points : 0) + (planes ? 9 : 0);
    }
};
bool textured_shade(ShadeMode mode) {
    return static_cast<unsigned>(mode) >= static_cast<unsigned>(ShadeMode::TextureReplace);
}
// Pixels whose centers lie within the outline's box, before any clipping.
template <std::size_t N>
Bounds outline(const std::array<Point, N>& points) {
    int x0 = points[0].x, y0 = points[0].y, x1 = x0, y1 = y0;
    for (const auto point : points) {
        x0 = std::min(x0, point.x); y0 = std::min(y0, point.y);
        x1 = std::max(x1, point.x); y1 = std::max(y1, point.y);
    }
    return intersect({(x0 + 7) >> 4, (y0 + 7) >> 4, (x1 + 8) >> 4, (y1 + 8) >> 4}, Bounds{});
}
bool clips(Bounds scissor, Bounds shape) {
    const auto left = intersect(scissor, shape);
    return left.x0 != shape.x0 || left.y0 != shape.y0 || left.x1 != shape.x1 || left.y1 != shape.y1;
}
Bounds screen_scissor(Bounds scissor) {
    const auto result = intersect(scissor, Bounds{});
    return result.empty() ? Bounds{0, 0, 0, 0} : result;
}
Layout layout_of(const RenderState& state, unsigned kind, unsigned points, bool textured, bool scissor) {
    Layout result;
    result.kind = kind; result.points = points; result.textured = textured; result.scissor = scissor;
    if (textured && !state.texture) throw std::invalid_argument("textured record has no image metadata");
    result.key_word = textured && (state.color_key || state.texture->pitch_bytes() != 2 * state.texture->width());
    result.colors = kind == 0 && state.color_write &&
        (state.shade == ShadeMode::Gouraud || state.shade == ShadeMode::TextureGouraudModulate);
    result.depth = state.depth_test || state.depth_write;
    result.effects = state.color_write && (state.blend != Blend::Replace || (kind == 0 && adds_color(state)));
    return result;
}
template <std::size_t N>
Layout triangle_layout(const std::array<Point, N>& points, const RenderState& state) {
    const bool textured = textured_shade(state.shade) && (state.color_write || state.color_key);
    return layout_of(state, 0, N, textured, clips(state.scissor, outline(points)));
}
Layout layout_of(const Primitive& primitive) {
    return std::visit([&](const auto& item) {
        using T = std::decay_t<decltype(item)>;
        if constexpr (std::is_same_v<T, Triangle>) return triangle_layout(item.source.points, item.state);
        else if constexpr (std::is_same_v<T, Rect>) return layout_of(item.state, 1, 2, false, false);
        else if constexpr (std::is_same_v<T, Line>)
            return layout_of(item.state, 2, 2, false, clips(item.state.scissor, Bounds{}));
        else return layout_of(item.state, 3, 3, true, false);
    }, primitive);
}

std::uint32_t scaled_word(std::int64_t value) {
    if (scaled_value(value) != value) throw std::invalid_argument("plane value is not representable");
    const std::uint64_t size = static_cast<std::uint64_t>(value < 0 ? -value : value);
    unsigned shift = 0;
    while ((size >> (4 + shift)) >= (1u << 27)) ++shift;
    const auto mantissa = static_cast<std::uint32_t>(size >> (4 + shift));
    return ((value < 0 ? 0u - mantissa : mantissa) << 4) | shift;
}
std::int64_t scaled_word_value(std::uint32_t word) {
    const unsigned shift = word & 15u;
    if (shift > 11) return 0;
    const std::int64_t magnitude = word >> 4;
    return ((word >> 31) != 0 ? magnitude - (std::int64_t{1} << 28) : magnitude) * (std::int64_t{16} << shift);
}
std::uint32_t rgb_word(Color color) {
    return color.r | (static_cast<std::uint32_t>(color.g) << 8) | (static_cast<std::uint32_t>(color.b) << 16);
}
Color word_rgb(std::uint32_t word) {
    return {static_cast<std::uint8_t>(word), static_cast<std::uint8_t>(word >> 8), static_cast<std::uint8_t>(word >> 16)};
}
unsigned log2_size(std::uint32_t value) {
    unsigned result = 0;
    while ((1u << result) != value) ++result;
    return result;
}

class RecordWriter {
public:
    RecordWriter(const Layout& layout, const RenderState& state, const std::optional<TextureDescriptor>& texture)
        : layout_(layout) {
        validate_state_fields(state);
        Color color = state.color;
        if (layout.colors) color = {0, 0, 0};
        else if (layout.textured && state.shade != ShadeMode::TextureFlatModulate &&
                 state.shade != ShadeMode::TextureGouraudModulate) color = {255, 255, 255};
        put(rgb_word(color) | (layout.kind << 24) | (layout.kind == 0 && layout.points == 4 ? 1u << 26 : 0u) |
            (layout.textured ? 1u << 27 : 0u) | (layout.key_word ? 1u << 28 : 0u) | (layout.scissor ? 1u << 29 : 0u) |
            (layout.colors ? 1u << 30 : 0u) | (layout.depth ? 1u << 31 : 0u));
        if (layout.scissor) {
            const auto box = screen_scissor(state.scissor);
            put(static_cast<std::uint32_t>(box.x0) | (static_cast<std::uint32_t>(box.y0) << 16));
            put(static_cast<std::uint32_t>(box.x1) | (static_cast<std::uint32_t>(box.y1) << 16));
        }
        if (layout.textured) {
            if (!texture) throw std::invalid_argument("textured record needs a GPU texture descriptor");
            require_texture(*texture);
            if (texture->width != static_cast<unsigned>(state.texture->width()) ||
                texture->height != static_cast<unsigned>(state.texture->height()) ||
                texture->pitch_bytes != static_cast<unsigned>(state.texture->pitch_bytes()))
                throw std::invalid_argument("packed texture descriptor differs from bound image");
            put((texture->base >> 2) | (log2_size(texture->width) << 21) | (log2_size(texture->height) << 25) |
                (state.address_u == AddressMode::Repeat ? 1u << 29 : 0u) |
                (state.address_v == AddressMode::Repeat ? 1u << 30 : 0u));
        }
        if (layout.key_word) put(state.color_key.value_or(0) | ((texture->pitch_bytes / 4) << 16));
    }
    void points(const Point* list, const RenderState& state, bool cull) {
        for (unsigned i = 0; i < layout_.points; ++i) {
            if (list[i].x < 0 || list[i].x > maximum_point || list[i].y < 0 || list[i].y > maximum_point)
                throw std::invalid_argument("record point outside its Q4 range");
            auto word = static_cast<std::uint32_t>(list[i].x) | (static_cast<std::uint32_t>(list[i].y) << 16);
            if (i == 0) word |= (state.color_write ? 1u << 14 : 0u) | (state.depth_test ? 1u << 15 : 0u) |
                                (state.depth_write ? 1u << 30 : 0u) | (state.color_key && layout_.textured ? 1u << 31 : 0u);
            if (i == 1) word |= (static_cast<std::uint32_t>(state.depth_func) << 14) | (cull ? 1u << 30 : 0u) |
                                (layout_.effects ? 1u << 31 : 0u);
            put(word);
        }
        if (layout_.effects) put((layout_.kind == 0 && adds_color(state) ? rgb_word(state.added_color) : 0u) |
                                 (state.opacity << 24) | (static_cast<std::uint32_t>(state.blend) << 29));
    }
    void plane(const Plane& value, bool depth = false) {
        put(depth ? static_cast<std::uint32_t>(value.seed) : scaled_word(value.seed));
        put(scaled_word(value.step_x)); put(scaled_word(value.step_y));
    }
    void put(std::uint32_t word) {
        bytes_.resize(bytes_.size() + 4);
        write_u32(bytes_, bytes_.size() - 4, word);
    }
    std::vector<std::uint8_t> finish() {
        if (bytes_.size() != 4u * layout_.words()) throw std::logic_error("record size differs from its layout");
        return std::move(bytes_);
    }
private:
    Layout layout_;
    std::vector<std::uint8_t> bytes_;
};

template <class Source>
std::vector<std::uint8_t> encode_corners(const Source& source, const RenderState& state,
                                         const std::optional<TextureDescriptor>& texture) {
    const auto layout = triangle_layout(source.points, state);
    RecordWriter record(layout, state, texture);
    record.points(source.points.data(), state, source.cull_negative);
    if (layout.depth) {
        if (layout.textured) record.plane(source.depth_plane, true);
        else for (const auto value : source.depth) record.put(value);
    }
    if (layout.colors) for (unsigned i = 0; i < layout.points; ++i)
        record.put(rgb_word(source.colors[i]) | (adds_color(state) ? static_cast<std::uint32_t>(source.added[i]) << 24 : 0u));
    if (layout.textured) for (const auto* plane : {&source.q, &source.u, &source.v}) record.plane(*plane);
    return record.finish();
}

} // namespace

std::array<TriangleSource, 2> split_strip(const TriangleStrip& strip) {
    std::array<TriangleSource, 2> result;
    constexpr std::array<std::array<unsigned, 3>, 2> corners{{{{0, 1, 2}}, {{1, 3, 2}}}};
    for (unsigned half = 0; half < 2; ++half) {
        auto& triangle = result[half];
        for (unsigned i = 0; i < 3; ++i) {
            triangle.points[i] = strip.points[corners[half][i]];
            triangle.depth[i] = strip.depth[corners[half][i]];
            triangle.colors[i] = strip.colors[corners[half][i]];
            triangle.added[i] = strip.added[corners[half][i]];
        }
        triangle.depth_plane = strip.depth_plane;
        triangle.q = strip.q; triangle.u = strip.u; triangle.v = strip.v;
        triangle.cull_negative = strip.cull_negative;
    }
    return result;
}

std::size_t record_bytes(const Primitive& primitive) { return 4u * layout_of(primitive).words(); }

std::vector<std::uint8_t> encode_triangle(const TriangleSource& source, const RenderState& state,
                                          std::optional<TextureDescriptor> texture) {
    (void)derive_triangle(source, state); // Validates every field the GPU will use.
    return encode_corners(source, state, texture);
}
std::vector<std::uint8_t> encode_strip(const TriangleStrip& strip, const RenderState& state,
                                       std::optional<TextureDescriptor> texture) {
    for (const auto& half : split_strip(strip)) (void)derive_triangle(half, state);
    return encode_corners(strip, state, texture);
}

std::vector<std::uint8_t> encode_record(const Primitive& primitive, std::optional<TextureDescriptor> texture) {
    validate_primitive(primitive);
    if (const auto* triangle = std::get_if<Triangle>(&primitive))
        return encode_corners(triangle->source, triangle->state, texture);
    const auto layout = layout_of(primitive);
    return std::visit([&](const auto& item) -> std::vector<std::uint8_t> {
        using T = std::decay_t<decltype(item)>;
        if constexpr (std::is_same_v<T, Triangle>) throw std::logic_error("triangle handled above");
        else {
            RecordWriter record(layout, item.state, texture);
            if constexpr (std::is_same_v<T, Line>) {
                const std::array<Point, 2> points{Point{16 * item.a.x + 8, 16 * item.a.y + 8},
                                                  Point{16 * item.b.x + 8, 16 * item.b.y + 8}};
                record.points(points.data(), item.state, false);
            } else {
                // The host clips: only visible pixels reach the record.
                auto box = intersect(intersect(item.bounds, item.state.scissor), Bounds{});
                const bool empty = box.empty();
                if (empty) box = {0, 0, 0, 0};
                const Point first{16 * box.x0, 16 * box.y0}, last{16 * box.x1, 16 * box.y1};
                if constexpr (std::is_same_v<T, Rect>) {
                    const std::array<Point, 2> points{first, last};
                    record.points(points.data(), item.state, false);
                } else {
                    const Point source = empty ? Point{0, 0} :
                        Point{16 * (item.source_x + box.x0 - item.bounds.x0),
                              16 * (item.source_y + box.y0 - item.bounds.y0)};
                    const std::array<Point, 3> points{source, first, last};
                    record.points(points.data(), item.state, false);
                }
            }
            if (layout.depth) record.put(item.depth << 8);
            return record.finish();
        }
    }, primitive);
}

DecodedRecord decode_record(const std::vector<std::uint8_t>& bytes) {
    if (bytes.size() % 4 != 0 || bytes.size() < 4 * minimum_record_words || bytes.size() > maximum_record_bytes)
        throw std::invalid_argument("invalid record length");
    std::size_t cursor = 0;
    const auto next = [&] {
        const auto word = read_u32(bytes, cursor); // Throws past the end.
        cursor += 4;
        return word;
    };
    const auto header = next();
    Layout layout;
    layout.kind = (header >> 24) & 3u;
    const bool two = (header >> 26) & 1u;
    layout.textured = (header >> 27) & 1u; layout.key_word = (header >> 28) & 1u;
    layout.scissor = (header >> 29) & 1u; layout.colors = (header >> 30) & 1u; layout.depth = (header >> 31) & 1u;
    layout.points = layout.kind == 0 ? (two ? 4 : 3) : (layout.kind == 3 ? 3 : 2);
    // The second point tells whether an effects word follows the points.
    const std::size_t second = 2 + (layout.scissor ? 2 : 0) + (layout.textured ? 1 : 0) + (layout.key_word ? 1 : 0);
    layout.effects = (read_u32(bytes, 4 * second) >> 31) != 0;
    if ((layout.kind != 0 && (two || layout.colors)) ||
        ((layout.kind == 1 || layout.kind == 2) && layout.textured) || (layout.kind == 3 && !layout.textured) ||
        (layout.key_word && !layout.textured) || bytes.size() != 4u * layout.words())
        throw std::invalid_argument("record header does not match its kind or length");
    RenderState state;
    state.color = word_rgb(header);
    if (layout.scissor) {
        const auto first = next(), last = next();
        if (((first | last) & 0xfe00fc00u) != 0) throw std::invalid_argument("record scissor exceeds its fields");
        state.scissor = {static_cast<int>(first & 0xffffu), static_cast<int>(first >> 16),
                         static_cast<int>(last & 0xffffu), static_cast<int>(last >> 16)};
    }
    DecodedRecord result;
    std::uint32_t key_word = 0;
    if (layout.textured) {
        const auto word = next();
        if ((word >> 31) != 0) throw std::invalid_argument("reserved texture bit is set");
        TextureDescriptor texture{(word & 0x1fffffu) << 2, 1u << ((word >> 21) & 15u), 1u << ((word >> 25) & 15u), 0};
        state.address_u = (word >> 29) & 1u ? AddressMode::Repeat : AddressMode::Clamp;
        state.address_v = (word >> 30) & 1u ? AddressMode::Repeat : AddressMode::Clamp;
        if (layout.key_word) key_word = next();
        texture.pitch_bytes = layout.key_word ? (key_word >> 16) * 4 : 2 * texture.width;
        require_texture(texture);
        state.texture = Image::descriptor(static_cast<int>(texture.width), static_cast<int>(texture.height),
                                          static_cast<int>(texture.pitch_bytes));
        result.texture = texture;
    }
    TriangleStrip strip;
    for (unsigned i = 0; i < layout.points; ++i) {
        const auto word = next();
        const auto spare = word & 0xc000c000u;
        if (i == 0) {
            state.color_write = (word >> 14) & 1u; state.depth_test = (word >> 15) & 1u;
            state.depth_write = (word >> 30) & 1u;
            if ((word >> 31) != 0 && layout.textured) state.color_key = static_cast<std::uint16_t>(key_word);
            if ((state.depth_test || state.depth_write) && !layout.depth)
                throw std::invalid_argument("record uses depth without depth words");
        } else if (i == 1) {
            if (((word >> 14) & 3u) == 3) throw std::invalid_argument("invalid depth function");
            state.depth_func = static_cast<DepthFunc>((word >> 14) & 3u);
            strip.cull_negative = (word >> 30) & 1u;
        } else if (spare != 0) throw std::invalid_argument("reserved point bits are set");
        strip.points[i] = {static_cast<int>(word & 0x3fffu), static_cast<int>((word >> 16) & 0x3fffu)};
    }
    if (layout.effects) {
        const auto word = next();
        state.blend = static_cast<Blend>((word >> 29) & 3u); state.opacity = (word >> 24) & 31u;
        if ((word >> 31) != 0 || state.opacity > opacity_max) throw std::invalid_argument("invalid effects word");
        // Only a textured triangle with corner colors has an amount to add.
        if (layout.textured && layout.colors) state.added_color = word_rgb(word);
    }
    if (layout.kind != 0) {
        const auto depth = layout.depth ? next() >> 8 : 0;
        const auto pixel = [](Point point) { return Point{point.x >> 4, point.y >> 4}; };
        if (layout.kind == 2) {
            result.primitives.push_back(Line{pixel(strip.points[0]), pixel(strip.points[1]), state, depth});
        } else if (layout.kind == 1) {
            // Pixels whose centers the rectangle covers, clipped as drawn.
            const auto& p = strip.points;
            const Bounds box = intersect({(p[0].x + 7) >> 4, (p[0].y + 7) >> 4, (p[1].x + 8) >> 4, (p[1].y + 8) >> 4},
                                         state.scissor);
            state.scissor = {};
            if (!intersect(box, Bounds{}).empty()) result.primitives.push_back(Rect{box, state, depth});
        } else {
            const auto source = pixel(strip.points[0]), first = pixel(strip.points[1]), last = pixel(strip.points[2]);
            state.shade = rgb_word(state.color) == 0xffffffu ? ShadeMode::TextureReplace : ShadeMode::TextureFlatModulate;
            const Sprite sprite{{first.x, first.y, last.x, last.y}, source.x, source.y, state, depth};
            if (!intersect(intersect(sprite.bounds, state.scissor), Bounds{}).empty()) result.primitives.push_back(sprite);
        }
        for (const auto& primitive : result.primitives) validate_primitive(primitive);
        return result;
    }
    const auto plane = [&](bool depth) {
        Plane value;
        const auto seed = next();
        value.seed = depth ? static_cast<std::int64_t>(seed) : scaled_word_value(seed);
        value.step_x = scaled_word_value(next()); value.step_y = scaled_word_value(next());
        return value;
    };
    if (layout.depth) {
        if (layout.textured) strip.depth_plane = plane(true);
        else for (unsigned i = 0; i < layout.points; ++i) strip.depth[i] = next();
    }
    if (layout.colors) for (unsigned i = 0; i < layout.points; ++i) {
        const auto word = next();
        strip.colors[i] = word_rgb(word); strip.added[i] = static_cast<std::uint8_t>(word >> 24);
    }
    if (layout.textured) { strip.q = plane(false); strip.u = plane(false); strip.v = plane(false); }
    if (layout.textured) state.shade = layout.colors ? ShadeMode::TextureGouraudModulate :
        (rgb_word(state.color) == 0xffffffu ? ShadeMode::TextureReplace : ShadeMode::TextureFlatModulate);
    else state.shade = layout.colors ? ShadeMode::Gouraud : ShadeMode::Flat;
    const auto halves = split_strip(strip);
    for (unsigned half = 0; half < (two ? 2u : 1u); ++half)
        if (auto triangle = derive_triangle(halves[half], state)) result.primitives.push_back(*triangle);
    return result;
}

std::vector<std::uint8_t> encode_pass_descriptor(const PassDescriptor& descriptor) {
    validate_pass(descriptor);
    std::vector<std::uint8_t> result(pass_descriptor_bytes, 0);
    write_u32(result, 0, pass_descriptor_magic);
    write_u32(result, 4, static_cast<std::uint32_t>(descriptor.target));
    write_u32(result, 8, (descriptor.color_load == LoadOp::Clear ? 1u : 0u) |
                          (descriptor.depth_load == LoadOp::Clear ? 2u : 0u) |
                          (descriptor.depth_store == StoreOp::Discard ? 4u : 0u) |
                          (descriptor.skip_empty_tiles ? 8u : 0u));
    write_u32(result, 12, descriptor.clear_color); write_u32(result, 16, descriptor.clear_depth);
    write_u32(result, 20, descriptor.tile_table_address); write_u32(result, 24, tile_count);
    return result;
}
PassDescriptor decode_pass_descriptor(const std::vector<std::uint8_t>& bytes) {
    require_size(bytes, pass_descriptor_bytes);
    if (read_u32(bytes, 0) != pass_descriptor_magic || read_u32(bytes, 4) > 1 ||
        (read_u32(bytes, 8) & ~15u) != 0 || read_u32(bytes, 12) > 0xffffu ||
        read_u32(bytes, 16) > depth_max || read_u32(bytes, 24) != tile_count || read_u32(bytes, 28) != 0)
        throw std::invalid_argument("invalid pass descriptor fields");
    PassDescriptor result;
    result.target = static_cast<int>(read_u32(bytes, 4));
    result.color_load = (read_u32(bytes, 8) & 1u) ? LoadOp::Clear : LoadOp::Load;
    result.depth_load = (read_u32(bytes, 8) & 2u) ? LoadOp::Clear : LoadOp::Load;
    result.depth_store = (read_u32(bytes, 8) & 4u) ? StoreOp::Discard : StoreOp::Store;
    result.skip_empty_tiles = (read_u32(bytes, 8) & 8u) != 0;
    result.clear_color = read_u16(bytes, 12); result.clear_depth = read_u32(bytes, 16);
    result.tile_table_address = read_u32(bytes, 20);
    validate_pass(result);
    return result;
}
TileEntry decode_tile_entry(const std::vector<std::uint8_t>& bytes) {
    require_size(bytes, tile_entry_bytes);
    TileEntry result{read_u32(bytes, 0), read_u32(bytes, 4)};
    if (result.count > maximum_pass_references || (result.count == 0 && result.address != 0))
        throw std::invalid_argument("invalid tile list count or empty-list address");
    if (result.count != 0) validate_heap_range(result.address, 4ull * result.count);
    return result;
}

bool copy_command_empty(const CopyCommand& command) { return command.width == 0 || command.height == 0; }

bool copy_command_in_bounds(const CopyCommand& command) {
    if (copy_command_empty(command)) return true;
    const std::int64_t source_width = command.image_source ? command.image.width : screen_width;
    const std::int64_t source_height = command.image_source ? command.image.height : screen_height;
    const std::int64_t sx = command.source_origin.x, sy = command.source_origin.y;
    const std::int64_t dx = command.destination_origin.x, dy = command.destination_origin.y;
    const std::int64_t w = command.width, h = command.height;
    return w > 0 && h > 0 && sx >= 0 && sy >= 0 && dx >= 0 && dy >= 0 &&
           sx + w <= source_width && sy + h <= source_height &&
           dx + w <= screen_width && dy + h <= screen_height;
}

bool clip_copy_command(CopyCommand& command) {
    if (command.width <= 0 || command.height <= 0) return false;
    const std::int64_t source_width = command.image_source ? command.image.width : screen_width;
    const std::int64_t source_height = command.image_source ? command.image.height : screen_height;
    const std::int64_t sx = command.source_origin.x, sy = command.source_origin.y;
    const std::int64_t dx = command.destination_origin.x, dy = command.destination_origin.y;
    const auto x0 = std::max({std::int64_t{0}, -sx, -dx});
    const auto y0 = std::max({std::int64_t{0}, -sy, -dy});
    const auto x1 = std::min({std::int64_t{command.width}, source_width - sx, std::int64_t{screen_width} - dx});
    const auto y1 = std::min({std::int64_t{command.height}, source_height - sy, std::int64_t{screen_height} - dy});
    if (x0 >= x1 || y0 >= y1) return false;
    command.source_origin = {static_cast<int>(sx + x0), static_cast<int>(sy + y0)};
    command.destination_origin = {static_cast<int>(dx + x0), static_cast<int>(dy + y0)};
    command.width = static_cast<int>(x1 - x0);
    command.height = static_cast<int>(y1 - y0);
    return true;
}

std::vector<std::uint8_t> encode_copy_command(const CopyCommand& command) {
    if (command.target < 0 || command.target > 1 || command.source < 0 || command.source > 1 ||
        command.width < 0 || command.height < 0 || (command.image_source && command.source != 0))
        throw std::invalid_argument("invalid copy command state");
    if (command.image_source) texture_extent(command.image);
    else if (command.image != TextureDescriptor{}) throw std::invalid_argument("framebuffer copy has image metadata");
    if (!copy_command_in_bounds(command))
        throw std::invalid_argument("copy rectangle outside its source or the destination");
    std::vector<std::uint8_t> result(copy_payload_bytes, 0);
    write_u32(result, 0, command.image_source ? 1u : 0u);
    write_u32(result, 4, static_cast<std::uint32_t>(command.source));
    write_u32(result, 8, static_cast<std::uint32_t>(command.target));
    write_i32(result, 12, command.source_origin.x); write_i32(result, 16, command.source_origin.y);
    write_i32(result, 20, command.destination_origin.x); write_i32(result, 24, command.destination_origin.y);
    write_i32(result, 28, command.width); write_i32(result, 32, command.height);
    if (command.image_source) put_texture(result, 36, command.image);
    return result;
}
CopyCommand decode_copy_command(const std::vector<std::uint8_t>& bytes) {
    require_size(bytes, copy_payload_bytes);
    if (read_u32(bytes, 0) > 1 || read_u32(bytes, 4) > 1 || read_u32(bytes, 8) > 1 || read_u32(bytes, 52) != 0)
        throw std::invalid_argument("invalid copy command fields");
    CopyCommand result;
    result.image_source = read_u32(bytes, 0) != 0;
    result.source = static_cast<int>(read_u32(bytes, 4)); result.target = static_cast<int>(read_u32(bytes, 8));
    result.source_origin = {read_i32(bytes, 12), read_i32(bytes, 16)};
    result.destination_origin = {read_i32(bytes, 20), read_i32(bytes, 24)};
    result.width = read_i32(bytes, 28); result.height = read_i32(bytes, 32);
    result.image = get_texture(bytes, 36);
    encode_copy_command(result); // Same bounded validation for producer and consumer.
    return result;
}

namespace {

struct Upload {
    std::uint32_t address;
    std::shared_ptr<const std::vector<std::uint8_t>> bytes;
};

std::shared_ptr<const std::vector<std::uint8_t>> texture_pixels(const Image& image) {
    const auto extent = static_cast<std::uint64_t>(image.pitch_bytes()) * image.height();
    if (extent > memory_bytes - heap_base)
        throw std::invalid_argument("texture exceeds the shared GPU heap");
    auto bytes = std::make_shared<std::vector<std::uint8_t>>(static_cast<std::size_t>(extent), 0);
    for (int y = 0; y < image.height(); ++y) for (int x = 0; x < image.width(); ++x)
        write_u16(*bytes, static_cast<std::size_t>(y) * image.pitch_bytes() + 2u * x, image.at(x, y));
    return bytes;
}

void require_program(const Pass& pass, std::uint32_t first_sequence) {
    if (first_sequence == 0 || pass.primitives.size() > maximum_primitive_records)
        throw std::invalid_argument("invalid first sequence or too many primitive records");
    for (const auto& primitive : pass.primitives) validate_primitive(primitive);
}

HostProgram build_pass_heap(const Pass& pass, const TileBins& bins,
        const std::vector<std::optional<TextureDescriptor>>& bindings, HeapBuilder& heap) {
    std::vector<std::uint32_t> records;
    records.reserve(pass.primitives.size());
    for (std::size_t index = 0; index < pass.primitives.size(); ++index) {
        const auto record = encode_record(pass.primitives[index], bindings[index]);
        const auto address = heap.allocate(record.size());
        heap.put(address, record);
        records.push_back(encode_reference(address, record.size()));
    }
    std::array<TileEntry, tile_count> entries{};
    HostProgram result;
    for (std::size_t tile = 0; tile < bins.size(); ++tile) {
        const auto count = bins[tile].size();
        if (count > maximum_pass_references || result.reference_count + count > maximum_pass_references)
            throw std::invalid_argument("compiled pass exceeds reference counter capacity");
        result.reference_count += count;
        if (count == 0) continue;
        entries[tile] = {heap.allocate(4ull * count), static_cast<std::uint32_t>(count)};
        const auto offset = static_cast<std::size_t>(entries[tile].address - heap.base);
        for (std::size_t i = 0; i < count; ++i) write_u32(heap.bytes, offset + 4 * i, records.at(bins[tile][i]));
    }
    const auto table = heap.allocate(tile_count * tile_entry_bytes);
    const auto table_offset = static_cast<std::size_t>(table - heap.base);
    for (std::size_t tile = 0; tile < entries.size(); ++tile) {
        write_u32(heap.bytes, table_offset + tile * tile_entry_bytes, entries[tile].address);
        write_u32(heap.bytes, table_offset + tile * tile_entry_bytes + 4, entries[tile].count);
    }
    result.descriptor_address = heap.allocate(pass_descriptor_bytes);
    heap.put(result.descriptor_address, encode_pass_descriptor({pass.target, pass.color_load, pass.depth_load,
        pass.clear_color, pass.clear_depth, table, pass.depth_store, pass.skip_empty_tiles}));
    result.heap_bytes_used = heap.base - heap_base + heap.bytes.size();
    return result;
}

HostProgram encode_program(HostProgram result, const std::vector<Upload>& uploads,
                           std::uint32_t first_sequence) {
    constexpr std::size_t upload_chunk = maximum_upload_decoded_bytes;
    std::uint64_t packet_count = 2;
    for (const auto& upload : uploads) {
        packet_count += (upload.bytes->size() + upload_chunk - 1) / upload_chunk;
        result.upload_bytes += upload.bytes->size();
    }
    if (packet_count > static_cast<std::uint64_t>(std::numeric_limits<std::uint32_t>::max()) - first_sequence)
        throw std::overflow_error("compiled program requires a new sequence epoch");
    auto sequence = first_sequence;
    const auto append = [&](Opcode opcode, const std::vector<std::uint8_t>& payload) {
        auto packet = encode_packet(opcode, sequence++, payload);
        result.bytes.insert(result.bytes.end(), packet.begin(), packet.end());
    };
    for (const auto& upload : uploads) {
        for (std::size_t offset = 0; offset < upload.bytes->size(); offset += upload_chunk) {
            const auto length = std::min(upload_chunk, upload.bytes->size() - offset);
            const std::vector<std::uint8_t> bytes(upload.bytes->begin() + static_cast<std::ptrdiff_t>(offset),
                upload.bytes->begin() + static_cast<std::ptrdiff_t>(offset + length));
            append(Opcode::WriteHeap, encode_heap_upload(
                upload.address + static_cast<std::uint32_t>(offset), bytes));
        }
    }
    std::vector<std::uint8_t> payload(4);
    write_u32(payload, 0, result.descriptor_address); append(Opcode::SubmitPass, payload);
    result.fence_sequence = sequence; result.fence_token = sequence;
    write_u32(payload, 0, result.fence_token); append(Opcode::Fence, payload);
    result.next_sequence = sequence;
    return result;
}

} // namespace

HostProgram compile_pass(const Pass& pass, std::uint32_t first_sequence) {
    require_program(pass, first_sequence);
    HeapBuilder heap;
    std::unordered_map<const Image*, TextureDescriptor> textures;
    std::vector<std::optional<TextureDescriptor>> bindings(pass.primitives.size());
    std::uint64_t texture_bytes = 0;
    for (std::size_t index = 0; index < pass.primitives.size(); ++index) {
        const auto& primitive = pass.primitives[index];
        if (!needs_texture(primitive)) continue;
        const auto image = std::visit([](const auto& item) { return item.state.texture; }, primitive);
        if (!image || !image->texture_compatible()) throw std::invalid_argument("invalid host texture binding");
        const auto found = textures.find(image.get());
        if (found != textures.end()) { bindings[index] = found->second; continue; }
        const auto pixels = texture_pixels(*image);
        const auto address = heap.allocate(pixels->size());
        TextureDescriptor texture{address, static_cast<std::uint32_t>(image->width()),
            static_cast<std::uint32_t>(image->height()), static_cast<std::uint32_t>(image->pitch_bytes())};
        require_texture(texture);
        heap.put(address, *pixels);
        texture_bytes += pixels->size();
        textures.emplace(image.get(), texture);
        bindings[index] = texture;
    }
    auto result = build_pass_heap(pass, bin_primitives(pass.primitives), bindings, heap);
    result.texture_upload_bytes = result.resident_texture_bytes = texture_bytes;
    return encode_program(std::move(result), {{heap.base,
        std::make_shared<const std::vector<std::uint8_t>>(std::move(heap.bytes))}}, first_sequence);
}

struct HostPassCompiler::Impl {
    struct Resident {
        std::shared_ptr<const Image> image;
        TextureDescriptor descriptor;
        std::shared_ptr<const std::vector<std::uint8_t>> pixels;
    };
    std::vector<Resident> residents;
    std::vector<Resident> pending_residents;
    std::uint32_t end = heap_base;
    std::uint32_t pending_end = heap_base;
    bool pending = false;
};

HostPassCompiler::HostPassCompiler() : impl_(std::make_unique<Impl>()) {}
HostPassCompiler::~HostPassCompiler() = default;
HostPassCompiler::HostPassCompiler(HostPassCompiler&&) noexcept = default;
HostPassCompiler& HostPassCompiler::operator=(HostPassCompiler&&) noexcept = default;

HostProgram HostPassCompiler::compile(const Pass& pass, std::uint32_t first_sequence) {
    auto& state = *impl_;
    if (state.pending) throw std::logic_error("complete or reset the outstanding host pass before compiling another");
    require_program(pass, first_sequence);
    const auto bins = bin_primitives(pass.primitives);
    std::uint64_t transient_bytes = pass_descriptor_bytes + tile_count * tile_entry_bytes;
    for (const auto& primitive : pass.primitives) transient_bytes += record_bytes(primitive);
    std::uint64_t references = 0;
    for (const auto& bin : bins) references += bin.size();
    if (references > maximum_pass_references)
        throw std::invalid_argument("compiled pass exceeds reference counter capacity");
    transient_bytes += 4 * references;

    // Exact CPU snapshots prevent hash collisions and mutable aliases from
    // silently retaining stale pixels. The FPGA never sees this host storage.
    std::vector<Impl::Resident> active;
    std::uint64_t active_texture_bytes = 0;
    std::unordered_map<const Image*, std::size_t> images;
    std::vector<std::optional<std::size_t>> primitive_images(pass.primitives.size());
    for (std::size_t index = 0; index < pass.primitives.size(); ++index) {
        const auto& primitive = pass.primitives[index];
        if (!needs_texture(primitive)) continue;
        const auto image = std::visit([](const auto& item) { return item.state.texture; }, primitive);
        if (!image || !image->texture_compatible()) throw std::invalid_argument("invalid host texture binding");
        auto found = images.find(image.get());
        if (found == images.end()) {
            active_texture_bytes += static_cast<std::uint64_t>(image->pitch_bytes()) * image->height();
            if (active_texture_bytes + transient_bytes > memory_bytes - heap_base)
                throw std::invalid_argument("compiled pass exceeds the shared GPU heap");
            found = images.emplace(image.get(), active.size()).first;
            active.push_back({image, {0, static_cast<std::uint32_t>(image->width()),
                static_cast<std::uint32_t>(image->height()), static_cast<std::uint32_t>(image->pitch_bytes())},
                texture_pixels(*image)});
        }
        primitive_images[index] = found->second;
    }
    auto residents = state.residents;
    std::vector<Upload> uploads;
    std::uint64_t end = state.end;
    for (auto& texture : active) {
        const auto found = std::find_if(residents.begin(), residents.end(), [&](const auto& resident) {
            return resident.image.get() == texture.image.get() &&
                resident.descriptor.width == texture.descriptor.width &&
                resident.descriptor.height == texture.descriptor.height &&
                resident.descriptor.pitch_bytes == texture.descriptor.pitch_bytes;
        });
        if (found != residents.end()) {
            texture.descriptor = found->descriptor;
            if (*texture.pixels == *found->pixels) texture.pixels = found->pixels;
            else uploads.push_back({texture.descriptor.base, texture.pixels});
            *found = texture;
        } else {
            texture.descriptor.base = static_cast<std::uint32_t>(end);
            end += texture.pixels->size();
            residents.push_back(texture);
            uploads.push_back({texture.descriptor.base, texture.pixels});
        }
    }
    if (end + transient_bytes > memory_bytes) {
        // Older submissions have completed. Reclaim unused residents and pack
        // active textures again, uploading all moved/retained content explicitly.
        end = heap_base;
        residents.clear(); uploads.clear();
        for (auto& texture : active) {
            texture.descriptor.base = static_cast<std::uint32_t>(end);
            end += texture.pixels->size();
            residents.push_back(texture);
            uploads.push_back({texture.descriptor.base, texture.pixels});
        }
    }
    if (end + transient_bytes > memory_bytes)
        throw std::invalid_argument("compiled pass exceeds the shared GPU heap");
    for (const auto& texture : active) require_texture(texture.descriptor);
    HeapBuilder heap(static_cast<std::uint32_t>(end));
    std::vector<std::optional<TextureDescriptor>> bindings(pass.primitives.size());
    for (std::size_t index = 0; index < bindings.size(); ++index)
        if (primitive_images[index]) bindings[index] = active[*primitive_images[index]].descriptor;
    auto result = build_pass_heap(pass, bins, bindings, heap);
    result.resident_texture_bytes = end - heap_base;
    for (const auto& upload : uploads) result.texture_upload_bytes += upload.bytes->size();
    uploads.push_back({heap.base, std::make_shared<const std::vector<std::uint8_t>>(std::move(heap.bytes))});
    result = encode_program(std::move(result), uploads, first_sequence);
    // Commit only after the caller observes the successful matching fence.
    state.pending_residents = std::move(residents);
    state.pending_end = static_cast<std::uint32_t>(end);
    state.pending = true;
    return result;
}

void HostPassCompiler::complete() {
    auto& state = *impl_;
    if (!state.pending) throw std::logic_error("no outstanding host pass to complete");
    state.residents = std::move(state.pending_residents);
    state.end = state.pending_end;
    state.pending = false;
}
void HostPassCompiler::reset() {
    impl_ = std::make_unique<Impl>();
}

} // namespace nano_gpu::hw
