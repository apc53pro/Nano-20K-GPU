#include "Vnano_gpu_core.h"
#include "Vnano_gpu_core___024root.h"
#include "verilated.h"
#include "verilated_vcd_c.h"
#include "sdram_model.hpp"
#include "nano_gpu/demo.hpp"
#include "nano_gpu/hw/protocol.hpp"

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <fstream>
#include <functional>
#include <iostream>
#include <iomanip>
#include <limits>
#include <map>
#include <memory>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>
#ifdef NANO_GPU_RTL_SDL
#include <SDL.h>
#endif

namespace {
#ifdef NANO_GPU_BOARD_PROFILE
constexpr std::uint64_t kBenchClockHz = 67500000; // Tang board core
#else
constexpr std::uint64_t kBenchClockHz = 50400000; // nominal label only
#endif
using namespace nano_gpu;
struct WindowClosed {};

struct Options {
    bool headless = false, verify = false, self_test = false, benchmark = false, profile = false;
    unsigned frames = 0;
    DemoScene scene = DemoScene::Showcase;
    long double time = 0, step = 1.0L / 60;
    std::string stats, output, trace, scanout_log;
};

Options parse(int argc, char** argv) {
    Options out;
    for (int i = 1; i < argc; ++i) {
        const std::string arg = argv[i];
        const auto value = [&]() -> std::string {
            if (++i == argc) throw std::invalid_argument("missing value for " + arg);
            return argv[i];
        };
        if (arg == "--headless") out.headless = true;
        else if (arg == "--self-test") { out.self_test = true; out.headless = true; }
        else if (arg == "--benchmark") { out.benchmark = true; out.headless = true; }
        else if (arg == "--profile") out.profile = true;
        else if (arg == "--verify") out.verify = true;
        else if (arg == "--frames") out.frames = static_cast<unsigned>(std::stoul(value()));
        else if (arg == "--time") out.time = std::stold(value());
        else if (arg == "--step") out.step = std::stold(value());
        else if (arg == "--stats") out.stats = value();
        else if (arg == "--output") out.output = value();
        else if (arg == "--trace") out.trace = value();
        else if (arg == "--scanout-log") out.scanout_log = value();
        else if (arg == "--scene") {
            const auto name = value();
            if (name == "showcase") out.scene = DemoScene::Showcase;
            else if (name == "perspective") out.scene = DemoScene::Perspective;
            else if (name == "overdraw") out.scene = DemoScene::Overdraw;
            else if (name == "opaque") out.scene = DemoScene::Opaque;
            else throw std::invalid_argument("unknown scene " + name);
        } else if (arg == "--help") {
            std::cout << "RTL GPU (Verilator; C++ is host, external SDRAM and independent oracle)\n"
                "--headless --verify --scene showcase|perspective|overdraw|opaque\n"
                "--frames N --time S --step S --stats FILE.json --output FILE.ppm --trace FILE.vcd\n"
                "--scanout-log FILE.csv (every complete displayed frame, including failures)\n"
                "--self-test (command, copy, LOAD and recovery regressions)\n"
                "--benchmark (oracle-checked attachment/pass timing; --stats FILE.json; --profile state shares)\n";
            std::exit(0);
        } else throw std::invalid_argument("unknown argument " + arg);
    }
    if (out.headless && out.frames == 0) out.frames = 1;
    if (out.frames > 1000000) throw std::invalid_argument("too many frames");
    return out;
}

std::uint64_t hash(const std::vector<std::uint16_t>& pixels) {
    std::uint64_t result = 14695981039346656037ull;
    for (auto pixel : pixels) for (unsigned byte = 0; byte != 2; ++byte) {
        result ^= static_cast<std::uint8_t>(pixel >> (8 * byte)); result *= 1099511628211ull;
    }
    return result;
}

std::string hash_string(const std::vector<std::uint16_t>& pixels) {
    std::ostringstream result;
    result << std::hex << std::setfill('0') << std::setw(16) << hash(pixels);
    return result.str();
}

class Simulation {
public:
    VerilatedContext context;
    Vnano_gpu_core dut{&context};
    rtl::SdramPinsModel memory;
    std::unique_ptr<VerilatedVcdC> trace;
    std::ofstream scanout_log;
    std::vector<std::uint16_t> working = std::vector<std::uint16_t>(screen_width * screen_height), display = working;
    std::vector<std::uint16_t> expected_scanout;
    std::uint64_t cycles = 0, completed_frames = 0, last_submission_cycles = 0;
    std::uint32_t board_ticks = 0;        // board profile: pixel/host tick accumulator
    std::uint64_t checked_scanout_frames = 0, black_scanout_frames = 0;
    unsigned active_pixels = 0;
    std::string phase = "boot";
    bool host_rising = false, host_falling = false, write_accepted = false;
    std::function<void()> pump;
    // Simulation-only state histograms (Verilator public_flat_rd metadata).
    bool profiling = false;
    std::array<std::uint64_t, 256> core_states{}, memory_states{}, tile_states{};
    std::array<std::uint64_t, 3> raster_cycles{}; // covered, empty, texture stall
    void sample_states() {
        if (dut.rootp->nano_gpu_core__DOT__tile_renderer__DOT__state == 8) {
            const bool inside = dut.rootp->nano_gpu_core__DOT__tile_renderer__DOT__inside_sample;
            const bool texture = dut.rootp->nano_gpu_core__DOT__tile_renderer__DOT__need_texture;
            const bool ready = dut.rootp->nano_gpu_core__DOT__tile_renderer__DOT__fragment_ready;
            ++raster_cycles[!inside ? 1 : (texture && !ready ? 2 : 0)];
        }
        ++core_states[dut.rootp->nano_gpu_core__DOT__state];
        ++memory_states[dut.rootp->nano_gpu_core__DOT__memory_service__DOT__state];
        ++tile_states[dut.rootp->nano_gpu_core__DOT__tile_renderer__DOT__state];
    }

    explicit Simulation(const std::string& trace_path, const std::string& scanout_path = {}) {
        dut.clk = 0; dut.reset = 1; dut.host_clk = 0; dut.abort_request = 0;
        dut.host_wr_valid = 0; dut.host_wr_data = 0; dut.host_rd_req = 0; dut.host_reg_addr = 0;
        dut.sd_dq_in = 0xcdcdcdcdu; dut.pixel_advance = 0;
        if (!scanout_path.empty()) {
            scanout_log.open(scanout_path);
            if (!scanout_log) throw std::runtime_error("cannot open scanout log " + scanout_path);
            scanout_log << "frame,core_cycle,phase,nonzero_pixels,color_fnv1a64,verified\n";
        }
        if (!trace_path.empty()) {
            context.traceEverOn(true); trace = std::make_unique<VerilatedVcdC>();
            dut.trace(trace.get(), 8); trace->open(trace_path.c_str());
        }
        for (unsigned edge = 0; edge < 16; ++edge) tick(false);
        dut.reset = 0;
        wait([&] { return dut.ready; }, "SDRAM initialization and attachment boot");
        phase = "idle";
    }
    ~Simulation() { if (trace) trace->close(); dut.final(); }

    void tick(bool check_fault = true) {
        dut.clk = 0; dut.eval(); context.timeInc(1); if (trace) trace->dump(context.time());
#ifdef NANO_GPU_BOARD_PROFILE
        // Board profile: 67.5 MHz core with 25.2 MHz external pixel ticks and
        // virtual host, 252 of every 675 core cycles (gaps of 2 and 3).
        board_ticks += 252u;
        const bool next_host = board_ticks >= 675u;
        if (next_host) board_ticks -= 675u;
        dut.pixel_advance = next_host;
#else
        const bool next_host = (cycles & 3u) >= 2u;
#endif
        host_rising = !dut.host_clk && next_host;
        host_falling = dut.host_clk && !next_host;
        write_accepted = host_rising && dut.host_wr_valid && dut.host_wr_ready;
        dut.host_clk = next_host; dut.eval();
        rtl::SdramPinsModel::Pins pins;
        pins.cke=dut.sd_cke; pins.cs_n=dut.sd_cs_n; pins.ras_n=dut.sd_ras_n;
        pins.cas_n=dut.sd_cas_n; pins.we_n=dut.sd_we_n; pins.bank=dut.sd_ba;
        pins.address=dut.sd_addr; pins.dq_oe=dut.sd_dq_oe; pins.dq_out=dut.sd_dq_out; pins.dqm=dut.sd_dqm;
        const bool pixel_tick = dut.video_pixel_ce;
        dut.clk = 1; dut.eval();
        dut.sd_dq_in = memory.rising_edge(pins); dut.eval();
        context.timeInc(1); if (trace) trace->dump(context.time());
        ++cycles;
        if (profiling) sample_states();
        if (pixel_tick && !dut.reset) {
            if (dut.video_de && dut.video_x < screen_width && dut.video_y < screen_height) {
                if (dut.video_x == 0 && dut.video_y == 0) active_pixels = 0;
                working[dut.video_y * screen_width + dut.video_x] = dut.video_rgb565;
                ++active_pixels;
                if (dut.video_x == screen_width - 1 && dut.video_y == screen_height - 1) {
                    if (active_pixels != screen_width * screen_height)
                        throw std::runtime_error("incomplete RTL scanout frame");
                    display = working; ++completed_frames;
                    const auto nonzero = std::count_if(display.begin(), display.end(), [](auto pixel) { return pixel != 0; });
                    if (nonzero == 0) ++black_scanout_frames;
                    const bool checked = !expected_scanout.empty();
                    const bool matched = !checked || display == expected_scanout;
                    if (scanout_log) {
                        scanout_log << completed_frames << ',' << cycles << ',' << phase << ',' << nonzero << ','
                                    << hash_string(display) << ',' << (checked && matched ? "true" : "false") << '\n';
                        scanout_log.flush();
                    }
                    if (checked) {
                        ++checked_scanout_frames;
                        if (!matched) throw std::runtime_error("RTL scanout mismatch frame=" + std::to_string(completed_frames) +
                            " phase=" + phase + " cycle=" + std::to_string(cycles) +
                            " expected=" + hash_string(expected_scanout) + " actual=" + hash_string(display));
                    }
                }
            }
        }
        if (check_fault && dut.fault)
            throw std::runtime_error("RTL GPU fault " + std::to_string(dut.fault_code) + " at cycle " + std::to_string(cycles));
        if (pump && cycles % 100000 == 0) pump();
        if (context.gotFinish()) throw std::runtime_error("RTL simulation finished unexpectedly");
    }
    template<class Predicate> void wait(Predicate predicate, const std::string& operation) {
        const auto start = cycles;
        while (!predicate()) {
            tick();
            if (cycles - start > 500000000ull) throw std::runtime_error("RTL timeout: " + operation);
        }
    }
    void send(const std::vector<std::uint8_t>& bytes) {
        dut.host_rd_req = 0; dut.host_reg_addr = 0;
        for (const auto byte : bytes) {
            while (dut.host_clk) tick(); // Change data at a falling host edge.
            dut.host_wr_data = byte; dut.host_wr_valid = 1;
            do { tick(); } while (!write_accepted);
        }
        while (dut.host_clk) tick();
        dut.host_wr_valid = 0; tick();
    }
    std::vector<std::uint8_t> reply(hw::Opcode opcode, std::uint32_t sequence) {
        std::vector<std::uint8_t> result;
        dut.host_wr_valid = 0; dut.host_reg_addr = 0; dut.host_rd_req = 1;
        auto expected = std::size_t{16}; const auto start = cycles;
        while (result.size() < expected) {
            tick();
            if (host_falling && dut.host_rd_valid) {
                result.push_back(dut.host_rd_data);
                if (result.size() == 16) {
                    if (hw::read_u32(result, 0) != 0x5550474e || result[4] != hw::protocol_major || result[5] != hw::protocol_minor ||
                        hw::read_u16(result, 6) != (static_cast<unsigned>(opcode) | 0x8000u) ||
                        hw::read_u32(result, 12) != sequence || hw::read_u32(result, 8) > 780)
                        throw std::runtime_error("invalid RTL response header");
                    expected += hw::read_u32(result, 8);
                }
            }
            if (cycles - start > 500000000ull) throw std::runtime_error("RTL response timed out");
        }
        dut.host_rd_req = 0;
        if (result.size() < 28 || hw::read_u32(result, 20) != 0) throw std::runtime_error("RTL command failed");
        return result;
    }
    void render(const hw::HostProgram& program) {
        phase = "submit";
        const auto start = cycles; send(program.bytes);
        const auto response = reply(hw::Opcode::Fence, program.fence_sequence);
        if (hw::read_u32(response, 24) != program.fence_token) throw std::runtime_error("wrong RTL fence token");
        last_submission_cycles = cycles - start;
        phase = "idle";
    }
    std::vector<std::uint8_t> command(hw::Opcode opcode, std::uint32_t sequence,
                                      const std::vector<std::uint8_t>& payload = {}) {
        send(hw::encode_packet(opcode, sequence, payload));
        return reply(opcode, sequence);
    }
    std::uint8_t read_register(unsigned address) {
        while (dut.host_clk) tick();
        dut.host_wr_valid = 0; dut.host_reg_addr = address; dut.host_rd_req = 1;
        const auto start = cycles;
        do {
            tick();
            if (cycles - start > 1000000) throw std::runtime_error("host register read timed out");
        } while (!host_falling || !dut.host_rd_valid);
        const auto value = dut.host_rd_data;
        dut.host_rd_req = 0; dut.host_reg_addr = 0;
        return value;
    }
    std::uint32_t scanout_underflows() {
        (void)read_register(1); // Coherent sideband snapshot; no command queue traffic.
        std::uint32_t value = 0;
        for (unsigned byte = 0; byte < 4; ++byte)
            value |= static_cast<std::uint32_t>(read_register(24 + byte)) << (byte * 8);
        return value;
    }
    void recover() {
        // The external chip is deliberately not reset or replaced.
        dut.host_wr_valid = 0; dut.host_rd_req = 0; dut.abort_request = 1;
        for (unsigned edge = 0; edge < 32; ++edge) tick(false);
        dut.abort_request = 0;
        const auto start = cycles;
        do {
            tick(false);
            if (cycles - start > 1000000) throw std::runtime_error("abort recovery timed out");
        } while (!dut.ready || dut.busy || dut.fault);
    }
    void present(int target, std::uint32_t sequence, const std::vector<std::uint16_t>* expected = nullptr) {
        phase = "present";
        std::vector<std::uint8_t> payload(8);
        hw::write_u32(payload, 0, target); hw::write_u32(payload, 4, sequence);
        send(hw::encode_packet(hw::Opcode::Present, sequence, payload));
        (void)reply(hw::Opcode::Present, sequence);
        // PRESENT replies during vertical blank. Publish at the final active
        // pixel, so the next completed capture must belong to the new front.
        // Keep checking that front during every later upload/render/idle frame.
        if (expected) expected_scanout = *expected;
        phase = "observe";
        const auto before = completed_frames;
        wait([&] { return completed_frames >= before + 1; }, "complete actual scanout");
        phase = "idle";
    }
    void compare(const Renderer& oracle) const {
        for (unsigned target = 0; target < 2; ++target) for (unsigned index = 0; index < screen_width * screen_height; ++index) {
            const auto packed = memory.inspect_word(hw::color_buffer_base(target) + (index & ~1u) * 2);
            const auto value = static_cast<std::uint16_t>(packed >> (16 * (index & 1u)));
            if (value != oracle.color(target)[index]) throw std::runtime_error("RTL RGB565 mismatch buffer=" +
                std::to_string(target) + " x=" + std::to_string(index % screen_width) + " y=" + std::to_string(index / screen_width) +
                " expected=" + std::to_string(oracle.color(target)[index]) + " actual=" + std::to_string(value));
        }
        for (unsigned index = 0; index < screen_width * screen_height; ++index) {
            const auto value = memory.inspect_word(hw::depth_buffer_base + index * 4);
            if (value != oracle.depth()[index]) throw std::runtime_error("RTL D24 mismatch at " + std::to_string(index) +
                " expected=" + std::to_string(oracle.depth()[index]) + " actual=" + std::to_string(value));
        }
    }
};

// A pass runs beside the command stream: heap uploads marked for it and one
// PRESENT of its target are accepted while it draws, everything else waits.
void overlap_test(Simulation& simulation) {
    const auto require = [](bool condition, const char* message) {
        if (!condition) throw std::runtime_error(std::string("RTL overlap test: ") + message);
    };
    const auto pass_running = [&] { return simulation.dut.rootp->nano_gpu_core__DOT__pstate != 4; };
    const auto front = [&] { return static_cast<int>(simulation.dut.rootp->nano_gpu_core__DOT__front_id); };
    std::uint32_t random = 0x6d2b79f5u, sequence = 1;
    const auto next = [&](std::uint32_t bound) {
        random ^= random << 13; random ^= random >> 17; random ^= random << 5; return random % bound;
    };
    const auto noise = [&](std::size_t length) {
        std::vector<std::uint8_t> bytes(length);
        for (auto& byte : bytes) byte = next(5) ? static_cast<std::uint8_t>(next(256)) : std::uint8_t{0};
        return bytes;
    };
    const auto words = [&](hw::Opcode opcode, const std::vector<std::uint32_t>& values) {
        std::vector<std::uint8_t> payload(4 * values.size());
        for (std::size_t i = 0; i < values.size(); ++i) hw::write_u32(payload, 4 * i, values[i]);
        simulation.send(hw::encode_packet(opcode, sequence, payload)); return sequence++;
    };
    const auto upload = [&](std::uint32_t address, const std::vector<std::uint8_t>& bytes, bool overlap) {
        simulation.send(hw::encode_packet(hw::Opcode::WriteHeap, sequence++, hw::encode_heap_upload(address, bytes, overlap)));
    };
    const auto fence = [&] { const auto own = words(hw::Opcode::Fence, {sequence}); (void)simulation.reply(hw::Opcode::Fence, own); };
    const std::uint32_t scratch = hw::memory_bytes - 0x20000;
    Pass pass = make_demo_pass(DemoScene::Overdraw, 0, 1.2L);
    std::uint32_t descriptor = 0;
    // Uploads the scene and starts it, leaving out the compiler's fence.
    const auto start = [&](int target) {
        pass.target = target;
        const auto program = hw::compile_pass(pass, sequence);
        descriptor = program.descriptor_address;
        simulation.send({program.bytes.begin(), program.bytes.end() - 20});
        sequence = program.fence_sequence;
    };
    const auto until_running = [&] { simulation.wait(pass_running, "the pass to start"); };
    const auto idle_target = [&] { return front() ^ 1; };
    const auto check_picture = [&](const char* message) {
        // The oracle starts by displaying buffer 0; the picture is the same in either.
        Renderer oracle; auto expected = pass; expected.target = 1;
        oracle.render(expected, RenderMode::Monolithic);
        for (unsigned index = 0; index < screen_width * screen_height; ++index) {
            const auto packed = simulation.memory.inspect_word(hw::color_buffer_base(pass.target) + (index & ~1u) * 2);
            require(static_cast<std::uint16_t>(packed >> (16 * (index & 1u))) == oracle.color(1)[index], message);
        }
    };

    simulation.expected_scanout.clear(); // This test swaps buffers itself.
    // Marked uploads finish during the pass; PRESENT answers after pass and swap.
    simulation.recover();
    start(idle_target());
    const int target = pass.target;
    until_running();
    const auto presented = words(hw::Opcode::Present, {static_cast<std::uint32_t>(target), 77});
    std::vector<std::vector<std::uint8_t>> sent;
    unsigned during = 0;
    for (unsigned i = 0; i < 24; ++i) {
        sent.push_back(noise(1 + next(956)));
        upload(scratch + i * 1024 + (i & 3), sent.back(), true);
        if (pass_running()) { ++during; require(front() != target, "swap before the pass ended"); }
    }
    require(during > 5, "marked uploads waited for the pass");
    (void)simulation.reply(hw::Opcode::Present, presented);
    require(!pass_running() && front() == target, "PRESENT answered before the pass and its swap");
    check_picture("overlapped uploads changed the picture");
    fence();
    for (unsigned i = 0; i < sent.size(); ++i) for (std::size_t byte = 0; byte < sent[i].size(); ++byte) {
        const auto address = scratch + i * 1024 + (i & 3) + static_cast<std::uint32_t>(byte);
        require(static_cast<std::uint8_t>(simulation.memory.inspect_word(address & ~3u) >> (8 * (address & 3))) == sent[i][byte],
                "overlapped upload stored a wrong byte");
    }
    // An unmarked upload waits, so it may replace the pass's own records.
    start(idle_target());
    upload(hw::heap_base, std::vector<std::uint8_t>(956, 0), false);
    fence(); check_picture("an unmarked upload ran during the pass");
    // completed_sequence stays before the pass until the pass ends.
    start(idle_target()); const auto drawn = sequence - 1;
    until_running();
    upload(scratch, noise(100), true); upload(scratch + 512, noise(100), true);
    simulation.wait([&] { return !pass_running() ||
        simulation.dut.rootp->nano_gpu_core__DOT__retired_sequence == sequence - 1; }, "uploads during the pass");
    require(pass_running() && simulation.dut.rootp->nano_gpu_core__DOT__completed_sequence < drawn,
            "completed_sequence passed an unfinished pass");
    simulation.wait([&] { return !pass_running(); }, "the pass to end");
    for (unsigned edge = 0; edge < 8; ++edge) simulation.tick();
    require(simulation.dut.rootp->nano_gpu_core__DOT__completed_sequence == sequence - 1, "completed_sequence did not catch up");
    // Abort at varied moments of pass, uploads and PRESENT, then draw exactly.
    for (unsigned round = 0; round < 3; ++round) {
        start(idle_target());
        if (round & 1) words(hw::Opcode::Present, {static_cast<std::uint32_t>(pass.target), 5});
        for (unsigned i = next(6); i; --i) upload(scratch + next(65536), noise(1 + next(956)), true);
        for (unsigned edge = next(60000); edge; --edge) simulation.tick();
        simulation.recover(); sequence = 1;
        start(idle_target()); fence(); check_picture("wrong picture after an aborted overlap");
    }
    // A malformed marked upload stops the pass and invalidates its target.
    start(idle_target()); until_running();
    auto malformed = hw::encode_heap_upload(scratch, noise(200), true); malformed.resize(malformed.size() - 9);
    bool faulted = false;
    try {
        simulation.send(hw::encode_packet(hw::Opcode::WriteHeap, sequence++, malformed));
        for (unsigned edge = 0; edge < 4000000; ++edge) simulation.tick();
    } catch (const std::runtime_error&) { if (!simulation.dut.fault) throw; faulted = true; }
    require(faulted && simulation.dut.fault_code == 3, "malformed overlapped upload did not fault");
    for (unsigned edge = 0; edge < 200000 && pass_running(); ++edge) simulation.tick(false);
    require(!pass_running() && !((simulation.dut.rootp->nano_gpu_core__DOT__color_valid >> pass.target) & 1),
            "faulted pass left a valid target");
    simulation.recover(); sequence = 1;
    start(idle_target()); fence(); check_picture("wrong picture after a faulted overlap");
    require(simulation.scanout_underflows() == 0, "scanout underflow during overlap");
    simulation.recover();
    std::cout << "Upload/PRESENT overlap: " << during << " of 24 marked uploads ran during a pass; waits, aborts and faults passed\n";
}

void self_test(Simulation& simulation) {
    const auto require = [](bool condition, const char* message) {
        if (!condition) throw std::runtime_error(std::string("RTL self-test: ") + message);
    };
    std::uint32_t sequence = 1;
    const auto caps = simulation.command(hw::Opcode::GetCaps, sequence++);
    require(caps.size() == 92 && hw::read_u32(caps, 32) == 8 * 1024 * 1024 &&
            hw::read_u32(caps, 80) == 640 && hw::read_u32(caps, 84) == 480, "capability reply");
    const auto status = simulation.command(hw::Opcode::GetStatus, sequence++);
    require(status.size() == 92 && hw::read_u32(status, 30) == 1, "initial coherent status epoch");
    auto expected_epoch = hw::read_u32(status, 30);

    const auto upload = [&](std::uint32_t address, const std::vector<std::uint8_t>& bytes) {
        for (std::size_t cursor = 0; cursor < bytes.size(); cursor += hw::maximum_upload_decoded_bytes) {
            const auto count = std::min(hw::maximum_upload_decoded_bytes, bytes.size() - cursor);
            const std::vector<std::uint8_t> chunk(bytes.begin() + static_cast<std::ptrdiff_t>(cursor),
                bytes.begin() + static_cast<std::ptrdiff_t>(cursor + count));
            simulation.send(hw::encode_packet(hw::Opcode::WriteHeap, sequence++,
                hw::encode_heap_upload(address + static_cast<std::uint32_t>(cursor), chunk)));
        }
    };
    const auto readback = [&](std::uint32_t address, unsigned length) {
        std::vector<std::uint8_t> payload(12);
        hw::write_u32(payload, 0, address); hw::write_u32(payload, 4, length);
        hw::write_u32(payload, 8, 0x12345678);
        const auto result = simulation.command(hw::Opcode::ReadMemory, sequence++, payload);
        require(result.size() == 36 + length && hw::read_u32(result, 24) == 0x12345678 &&
                hw::read_u32(result, 28) == address && hw::read_u32(result, 32) == length, "readback metadata");
        return std::vector<std::uint8_t>(result.begin() + 36, result.end());
    };
    const std::uint32_t heap = hw::heap_base;
    std::vector<std::uint8_t> bytes(513);
    for (unsigned i = 0; i < bytes.size(); ++i) bytes[i] = static_cast<std::uint8_t>(i * 37 + 11);
    upload(heap, bytes);
    require(readback(heap + 1, 512) == std::vector<std::uint8_t>(bytes.begin() + 1, bytes.end()),
            "unaligned multi-burst heap readback");
    upload(heap + 3, {0xa1, 0xb2, 0xc3});
    bytes[3] = 0xa1; bytes[4] = 0xb2; bytes[5] = 0xc3;
    require(readback(heap, 16) == std::vector<std::uint8_t>(bytes.begin(), bytes.begin() + 16),
            "byte masks preserve neighboring heap bytes");
    // Cross every signed-width boundary and the word/group/chunk boundaries
    // with all four upload codes. The final unaligned byte must not expose
    // the codec's deterministic zero-padding beyond the decoded extent.
    const std::array<std::uint32_t, 12> upload_words{{0, 0x7f, 0xffffff80u, 0x80,
        0xffffff7fu, 0x7fff, 0xffff8000u, 0x8000, 0xffff7fffu,
        0x80000000u, 0x7fffffffu, 0x89abcdefu}};
    std::vector<std::uint8_t> codec_bytes(hw::maximum_upload_decoded_bytes + 17, 0);
    for (std::size_t word = 0; 4 * word + 4 <= codec_bytes.size(); ++word)
        hw::write_u32(codec_bytes, 4 * word, upload_words[word % upload_words.size()]);
    codec_bytes.back() = 0xa7;
    const auto codec_address = heap + 1027;
    upload(codec_address - 1, std::vector<std::uint8_t>(codec_bytes.size() + 2, 0x5a));
    upload(codec_address, codec_bytes);
    for (std::size_t cursor = 0; cursor < codec_bytes.size(); cursor += 512) {
        const auto count = std::min<std::size_t>(512, codec_bytes.size() - cursor);
        require(readback(codec_address + static_cast<std::uint32_t>(cursor), count) ==
            std::vector<std::uint8_t>(codec_bytes.begin() + static_cast<std::ptrdiff_t>(cursor),
                                     codec_bytes.begin() + static_cast<std::ptrdiff_t>(cursor + count)),
            "encoded upload preserves signed widths and chunk/group boundaries");
    }
    require(readback(codec_address - 1, 1) == std::vector<std::uint8_t>({0x5a}) &&
            readback(codec_address + codec_bytes.size(), 1) == std::vector<std::uint8_t>({0x5a}),
            "encoded tail padding preserves neighboring byte guards");

    Renderer oracle;
    // Exercise raw list extents independently of the normal pass compiler.
    // The last list ends at the exact SDRAM limit and continues beyond the
    // size of the shared row RAM. An empty tile separates two live lists.
    {
        const auto table_address = heap + 0x4000;
        const auto descriptor_address = heap + 0x5000;
        constexpr unsigned long_list_size = 513;
        const auto last_list = hw::memory_bytes - 4 * long_list_size;
        const std::array<unsigned, 11> lengths{1, 2, 7, 8, 9, 15, 16, 17, 31, 32, long_list_size};
        hw::PassDescriptor descriptor;
        descriptor.tile_table_address = table_address;
        descriptor.clear_color = 0x24d3;
        upload(descriptor_address, hw::encode_pass_descriptor(descriptor));
        std::vector<std::uint8_t> table(300 * 8, 0);
        Pass ordered;
        ordered.clear_color = descriptor.clear_color;
        for (unsigned group = 0; group < lengths.size(); ++group) {
            const auto tile = group + (group != 0);
            const auto x = static_cast<int>(tile * 32);
            const auto list_address = group + 1 == lengths.size()
                ? last_list : heap + 0x2000 + group * 0x100 + (group % 8) * 4;
            const auto record_base = heap + group * 0x200;
            std::array<Primitive, 3> records{
                Rect{{x + 1, 1, x + 18, 5}, overlay_state({240, 15, 31}), 0x2a7},
                Line{{x + 2, 2}, {x + 16, 2}, overlay_state({15, 220, 59}), 0x2a7},
                Rect{{x + 8, 2, x + 22, 6}, overlay_state({29, 53, 246}), 0x3b8},
            };
            for (unsigned i = 0; i < records.size(); ++i) {
                auto configure_depth = [i](auto& draw) {
                    draw.state.depth_write = true;
                    draw.state.depth_test = i != 0;
                    draw.state.depth_func = i == 1 ? DepthFunc::LessEqual : DepthFunc::Less;
                };
                if (auto* rect = std::get_if<Rect>(&records[i])) configure_depth(*rect);
                else configure_depth(std::get<Line>(records[i]));
                upload(record_base + 128 * i, hw::encode_record(records[i]));
            }
            std::vector<std::uint8_t> list(lengths[group] * 4);
            if (lengths[group] == long_list_size) {
                // Give each entry its own visible pixel and D24 value so a
                // lost or repeated word cannot be hidden by later overlaps.
                const auto unique_base = heap + 0x10000;
                std::vector<std::uint8_t> unique_records;
                for (unsigned i = 0; i < lengths[group]; ++i) {
                    const int px = x + static_cast<int>(i % 32), py = static_cast<int>(i / 32);
                    auto draw = Rect{{px, py, px + 1, py + 1}, overlay_state({39, 87, 201}), 1000 + i};
                    draw.state.depth_write = true;
                    const auto record = hw::encode_record(draw);
                    hw::write_u32(list, 4 * i, hw::encode_reference(
                        unique_base + static_cast<std::uint32_t>(unique_records.size()), record.size()));
                    unique_records.insert(unique_records.end(), record.begin(), record.end());
                    ordered.primitives.push_back(draw);
                }
                upload(unique_base, unique_records);
            } else {
                for (unsigned i = 0; i < lengths[group]; ++i) {
                    const auto record = i % records.size();
                    hw::write_u32(list, 4 * i, hw::encode_reference(record_base + 128 * static_cast<unsigned>(record),
                                                                    hw::record_bytes(records[record])));
                    ordered.primitives.push_back(records[record]);
                }
            }
            upload(list_address, list);
            hw::write_u32(table, 8 * tile, list_address);
            hw::write_u32(table, 8 * tile + 4, lengths[group]);
        }
        upload(table_address, table);
        std::vector<std::uint8_t> submit(4), fence(4);
        hw::write_u32(submit, 0, descriptor_address);
        hw::write_u32(fence, 0, 0x6b98);
        simulation.send(hw::encode_packet(hw::Opcode::SubmitPass, sequence++, submit));
        const auto reply = simulation.command(hw::Opcode::Fence, sequence++, fence);
        require(hw::read_u32(reply, 24) == 0x6b98, "ordered reference list fence");
        oracle.render(ordered, RenderMode::Monolithic);
        simulation.compare(oracle);

        // Error categories must follow execution order, even within a burst.
        constexpr unsigned invalid_list_length = 17;
        const auto invalid_list_address = hw::memory_bytes - 4 * invalid_list_length;
        std::vector<std::uint8_t> fault_table(300 * 8), list(invalid_list_length * 4);
        hw::write_u32(fault_table, 0, invalid_list_address);
        const auto good = hw::encode_reference(heap, hw::record_bytes(ordered.primitives.front()));
        const auto word = [](unsigned words, std::uint32_t address) { return words << 24 | address; };
        auto bad_record = hw::encode_record(ordered.primitives.front());
        bad_record[11] |= 0x80; // reserved bit of the second point
        const auto bad_record_address = heap + 0x1800;
        const auto expect_list_fault = [&](unsigned count, unsigned bad_position,
                                           std::uint32_t pointer, unsigned category, bool invalid_first) {
            for (unsigned i = 0; i < invalid_list_length; ++i)
                hw::write_u32(list, 4 * i, good);
            if (invalid_first) {
                upload(bad_record_address, bad_record);
                hw::write_u32(list, 0, word(4, bad_record_address));
            }
            hw::write_u32(list, 4 * bad_position, pointer);
            hw::write_u32(fault_table, 4, count);
            upload(invalid_list_address, list);
            upload(table_address, fault_table);
            (void)simulation.command(hw::Opcode::Fence, sequence++, fence);
            const auto writes = simulation.memory.statistics().write_commands;
            simulation.send(hw::encode_packet(hw::Opcode::SubmitPass, sequence++, submit));
            for (unsigned edge = 0; edge < 15000 && !simulation.dut.fault; ++edge) simulation.tick(false);
            if (!simulation.dut.fault || simulation.dut.fault_code != category)
                throw std::runtime_error("RTL self-test: reference " + std::to_string(pointer) + " at " +
                    std::to_string(bad_position) + " expected fault " + std::to_string(category) + ", got " +
                    std::to_string(simulation.dut.fault_code));
            require(simulation.memory.statistics().write_commands == writes, "faulted first tile is never stored");
            simulation.recover();
            sequence = 1;
            ++expected_epoch;
            require(hw::read_u32(simulation.command(hw::Opcode::GetCaps, sequence++), 16) == expected_epoch,
                    "reference list fault advances the recovery epoch");
        };
        expect_list_fault(17, 3, word(4, heap + 2), 3, false);            // unaligned
        expect_list_fault(17, 15, good | 1u << 23, 3, false);              // past the memory
        expect_list_fault(17, 16, word(4, hw::memory_bytes - 12), 3, false); // ends past the memory
        expect_list_fault(17, 2, word(2, heap), 6, false);                 // shorter than any record
        expect_list_fault(17, 7, word(26, heap), 6, false);                // longer than any record
        expect_list_fault(17, 8, heap, 3, false);                          // no length
        expect_list_fault(17, 9, good | 1u << 29, 3, false);               // reserved bits
        expect_list_fault(17, 4, word(1, hw::depth_buffer_base) + (3u << 24), 3, false); // outside the heap
        expect_list_fault(17, 15, word(4, heap + 2), 6, true);
        expect_list_fault(17, 5, word(5, heap), 6, false);                 // longer than its contents
        expect_list_fault(17, 5, word(3, heap), 6, false);                 // shorter than its contents
        expect_list_fault(18, 16, good, 7, false);
        require(simulation.scanout_underflows() == 0, "reference list scanout continuity");
        std::cout << "11 ordered reference list extents and twelve ordered faults passed\n";
    }
    Pass pass; pass.clear_color = 0x18e3;
    pass.primitives.push_back(Rect{{3, 5, 31, 25}, overlay_state({241, 63, 27}), 0});
    // Give clipped/overlapping copies distinguishable source pixels, including
    // the far edges and the first two columns used by extreme-origin cases.
    pass.primitives.push_back(Rect{{0, 0, 1, 480}, overlay_state({17, 221, 83}), 0});
    pass.primitives.push_back(Rect{{1, 0, 2, 480}, overlay_state({73, 29, 243}), 0});
    pass.primitives.push_back(Rect{{637, 0, 640, 480}, overlay_state({231, 173, 19}), 0});
    pass.primitives.push_back(Rect{{0, 477, 640, 480}, overlay_state({29, 137, 241}), 0});
    auto program = hw::compile_pass(pass, sequence); sequence = program.next_sequence;
    simulation.render(program); oracle.render(pass, RenderMode::Monolithic); simulation.compare(oracle);
    hw::CopyCommand copy; copy.source = 1; copy.target = 1;
    copy.source_origin = {3, 5}; copy.destination_origin = {9, 8}; copy.width = 28; copy.height = 20;
    simulation.send(hw::encode_packet(hw::Opcode::CopyRect, sequence++, hw::encode_copy_command(copy)));
    std::vector<std::uint8_t> token(4); hw::write_u32(token, 0, 0xf00d);
    (void)simulation.command(hw::Opcode::Fence, sequence++, token);
    oracle.copy_rect(1, 1, copy.source_origin, copy.destination_origin, copy.width, copy.height, RenderMode::Monolithic);
    simulation.compare(oracle);
    // Generic pitched heap images, clipped destination and odd 16-bit lane.
    Image image(7, 5, 20); std::vector<std::uint8_t> image_bytes(100, 0);
    for (int y = 0; y < 5; ++y) for (int x = 0; x < 7; ++x) {
        image.at(x, y) = static_cast<std::uint16_t>(0x3100 + x * 13 + y * 71);
        hw::write_u16(image_bytes, y * 20 + x * 2, image.at(x, y));
    }
    upload(heap, image_bytes); copy.image_source = true; copy.source = 0;
    copy.image = {heap, 7, 5, 20}; copy.source_origin = {0, 0}; copy.destination_origin = {-2, 29}; copy.width = 7; copy.height = 5;
    {
        // The GPU does not clip: the host sends the clipped rectangle.
        auto sent = copy;
        require(hw::clip_copy_command(sent), "host clip emptied a visible image copy");
        simulation.send(hw::encode_packet(hw::Opcode::CopyRect, sequence++, hw::encode_copy_command(sent)));
    }
    (void)simulation.command(hw::Opcode::Fence, sequence++, token);
    oracle.copy_image(image, 1, copy.source_origin, copy.destination_origin, copy.width, copy.height, RenderMode::Monolithic);
    simulation.compare(oracle);

    const auto check_copy = [&](const char* name, const hw::CopyCommand& command) {
        try {
            // Host clipping, as the firmware does. A copy with nothing
            // visible goes out with zero size and its original origins,
            // which the GPU must treat as a no-op. The oracle clips itself.
            auto sent = command;
            if (!hw::clip_copy_command(sent)) sent.width = sent.height = 0;
            simulation.send(hw::encode_packet(hw::Opcode::CopyRect, sequence++, hw::encode_copy_command(sent)));
            (void)simulation.command(hw::Opcode::Fence, sequence++, token);
            if (command.image_source)
                oracle.copy_image(image, command.target, command.source_origin, command.destination_origin,
                                  command.width, command.height, RenderMode::Monolithic);
            else
                oracle.copy_rect(command.source, command.target, command.source_origin, command.destination_origin,
                                 command.width, command.height, RenderMode::Monolithic);
            // Compare both complete color buffers and every depth word, so a
            // clipped/no-op copy must also preserve all untouched attachments.
            simulation.compare(oracle);
        } catch (const std::exception& error) {
            throw std::runtime_error(std::string("RTL COPY case ") + name + ": " + error.what());
        }
    };
    struct CopyCase {
        const char* name;
        Point source, destination;
        int width, height;
    };
    const auto int_min = std::numeric_limits<std::int32_t>::min();
    const auto int_max = std::numeric_limits<std::int32_t>::max();
    const std::vector<CopyCase> framebuffer_copies{
        {"horizontal right overlap", {3, 5}, {9, 5}, 28, 20},
        {"horizontal left overlap", {9, 5}, {3, 5}, 28, 20},
        {"upward overlap", {9, 8}, {3, 2}, 28, 20},
        {"negative source X", {-2, 4}, {21, 31}, 8, 6},
        {"negative source Y", {4, -2}, {31, 21}, 8, 6},
        {"source right edge", {637, 6}, {39, 41}, 7, 3},
        {"source bottom edge", {5, 477}, {50, 45}, 3, 7},
        {"negative destination X", {3, 5}, {-2, 9}, 8, 4},
        {"negative destination Y", {3, 5}, {9, -2}, 8, 4},
        {"destination right/bottom edge", {3, 5}, {637, 477}, 10, 9},
        {"INT32_MIN source X", {int_min, 0}, {0, 0}, int_max, 1},
        {"INT32_MIN source Y", {0, int_min}, {0, 0}, 1, int_max},
        {"INT32_MAX source X", {int_max, 0}, {0, 0}, int_max, 1},
        {"INT32_MAX source Y", {0, int_max}, {0, 0}, 1, int_max},
        {"INT32_MIN destination X", {0, 0}, {int_min, 0}, int_max, 1},
        {"INT32_MIN destination Y", {0, 0}, {0, int_min}, 1, int_max},
        {"INT32_MAX destination X", {0, 0}, {int_max, 0}, int_max, 1},
        {"INT32_MAX destination Y", {0, 0}, {0, int_max}, 1, int_max},
        {"extreme X offsets with one visible pixel", {-int_max + 2, 5}, {-int_max + 1, 5}, int_max, 2},
        {"extreme Y offsets with visible pixels", {3, -int_max + 3}, {10, -int_max + 2}, 2, int_max},
        {"INT32_MAX extents clipped to two pixels", {637, 477}, {638, 478}, int_max, int_max},
        {"zero width with extreme origins", {int_min, int_max}, {int_max, int_min}, 0, int_max},
        {"zero height with extreme origins", {int_max, int_min}, {int_min, int_max}, int_max, 0},
        // Burst row copy: every source/destination pixel phase, odd and even
        // widths, rows spanning several 16-word bursts and one-pixel shifts.
        {"phase 0 to 1 odd width multi-burst", {4, 10}, {41, 70}, 101, 3},
        {"phase 1 to 0 odd width multi-burst", {5, 10}, {40, 74}, 101, 3},
        {"phase 1 to 1 even width", {7, 12}, {33, 80}, 100, 2},
        {"phase 0 to 0 odd width", {8, 12}, {32, 84}, 99, 2},
        {"phase 0 to 1 even width", {8, 13}, {33, 88}, 100, 2},
        {"phase 1 to 0 even width", {9, 13}, {32, 92}, 100, 2},
        {"full 640-pixel rows", {0, 100}, {0, 200}, 640, 4},
        {"same-row right shift by one", {10, 300}, {11, 300}, 300, 2},
        {"same-row left shift by one", {11, 302}, {10, 302}, 300, 2},
        {"downward overlap odd phase", {3, 310}, {6, 315}, 255, 12},
    };
    copy = {}; copy.source = 1; copy.target = 1;
    for (const auto& item : framebuffer_copies) {
        copy.source_origin = item.source; copy.destination_origin = item.destination;
        copy.width = item.width; copy.height = item.height;
        check_copy(item.name, copy);
    }
    // Reading the displayed front is legal; only the back may be written.
    copy.source = 0; copy.source_origin = {0, 0}; copy.destination_origin = {101, 103};
    copy.width = 5; copy.height = 3; check_copy("front-to-back source", copy);
    // The terminal's two large copies: whole front to back, and a front copy
    // shifted up one 16-pixel text row.
    copy.source_origin = {0, 0}; copy.destination_origin = {0, 0};
    copy.width = 640; copy.height = 480; check_copy("full-screen front-to-back", copy);
    copy.source_origin = {0, 16}; copy.destination_origin = {0, 0};
    copy.width = 640; copy.height = 464; check_copy("one-row scroll front-to-back", copy);
    const std::vector<CopyCase> image_copies{
        {"pitched image clipped source", {-2, -1}, {40, 60}, 10, 9},
        {"pitched image clipped destination", {0, 0}, {-3, -2}, 7, 5},
        {"pitched image all upper edges", {5, 3}, {639, 479}, 7, 5},
        {"pitched image huge extents", {6, 4}, {60, 70}, int_max, int_max},
        {"pitched image extreme visible X", {-int_max + 2, 2}, {-int_max + 1, 7}, int_max, 2},
        {"pitched image odd source to odd destination", {1, 0}, {41, 61}, 6, 5},
        {"pitched image odd source to even destination", {1, 1}, {42, 62}, 6, 4},
        {"pitched image even source to odd destination", {0, 1}, {43, 63}, 5, 4},
    };
    copy.image_source = true; copy.source = 0; copy.image = {heap, 7, 5, 20};
    for (const auto& item : image_copies) {
        copy.source_origin = item.source; copy.destination_origin = item.destination;
        copy.width = item.width; copy.height = item.height;
        check_copy(item.name, copy);
    }
    std::cout << framebuffer_copies.size() + image_copies.size() + 3
              << " additional COPY clipping/extreme/overlap/phase/burst oracle cases passed\n";

    pass.color_load = LoadOp::Load; pass.depth_load = LoadOp::Load; pass.primitives.clear();
    pass.primitives.push_back(Line{{0, 0}, {639, 479}, overlay_state({17, 191, 97}), 0});
    program = hw::compile_pass(pass, sequence); sequence = program.next_sequence;
    simulation.render(program); oracle.render(pass, RenderMode::Monolithic); simulation.compare(oracle);
    simulation.present(1, sequence++, &oracle.color(1)); oracle.queue_present(1); oracle.vertical_blank();
    require(simulation.display == oracle.front_color(), "post-copy/LOAD scanout");
    const auto before_upload_status = simulation.command(hw::Opcode::GetStatus, sequence++);
    const auto before_underflows = hw::read_u32(before_upload_status, 52);
    simulation.phase = "upload-stress";
    for (unsigned prefix = 0; prefix < 4; ++prefix) for (unsigned length : {1u, 2u, 3u, 4u, 60u, 61u, 62u, 63u, 64u, 65u, 70u}) {
        std::vector<std::uint8_t> expected(128, 0x5a), patch(length);
        for (unsigned i = 0; i < length; ++i) patch[i] = static_cast<std::uint8_t>(prefix * 47 + i * 13 + length);
        upload(heap, expected); upload(heap + prefix, patch);
        std::copy(patch.begin(), patch.end(), expected.begin() + prefix);
        require(readback(heap, 128) == expected, "staged upload prefix/tail byte masks");
    }
    std::vector<std::uint8_t> burst(hw::maximum_upload_decoded_bytes);
    for (unsigned i = 0; i < burst.size(); ++i) burst[i] = static_cast<std::uint8_t>(i * 29 + 7);
    // Maximum upload size, an unaligned three-byte prefix and the final SDRAM
    // byte all meet in one case. Guard bytes must survive native burst masks.
    const std::uint32_t end_upload = hw::memory_bytes - burst.size() - 1;
    upload(end_upload - 3, {0xa1, 0xb2, 0xc3});
    upload(hw::memory_bytes - 1, {0xe7});
    upload(end_upload, burst);
    require(readback(end_upload, 512) == std::vector<std::uint8_t>(burst.begin(), burst.begin() + 512),
            "maximum unaligned heap upload first 512 bytes");
    require(readback(end_upload + burst.size() - 512, 512) == std::vector<std::uint8_t>(burst.end() - 512, burst.end()),
            "maximum unaligned READ_MEMORY at heap end");
    require(readback(end_upload - 3, 3) == std::vector<std::uint8_t>({0xa1, 0xb2, 0xc3}) &&
            readback(hw::memory_bytes - 1, 1) == std::vector<std::uint8_t>({0xe7}),
            "maximum upload preserves prefix and final SDRAM byte guards");
    const auto before_stress_frames = simulation.checked_scanout_frames;
    for (unsigned i = 0; i < 520; ++i) upload(heap + i * burst.size(), burst);
    (void)simulation.command(hw::Opcode::Fence, sequence++, token);
    const auto after_upload_status = simulation.command(hw::Opcode::GetStatus, sequence++);
    require(hw::read_u32(after_upload_status, 52) == before_underflows, "host uploads cannot starve scanout");
    require(simulation.checked_scanout_frames > before_stress_frames, "upload stress spans a complete displayed frame");
    {
        // Overlapped PRESENT: uploads queued behind a PRESENT execute while it
        // waits for vertical blank; a later FENCE waits for the swap, and the
        // PRESENT reply precedes the FENCE reply. Start just after a vertical
        // blank, so the next one is a whole frame away.
        simulation.phase = "overlapped-present";
        simulation.expected_scanout.clear(); // The front changes mid-test.
        const auto frame = simulation.completed_frames;
        simulation.wait([&] { return simulation.completed_frames > frame; }, "frame boundary");
        // The capture completes within clocks of the vertical-blank pulse.
        for (unsigned edge = 0; edge < 5000; ++edge) simulation.tick();
        std::vector<std::uint8_t> payload(8);
        hw::write_u32(payload, 0, 0); hw::write_u32(payload, 4, 0x0b5e);
        const auto present_sequence = sequence++;
        simulation.send(hw::encode_packet(hw::Opcode::Present, present_sequence, payload));
        std::vector<std::uint8_t> data(2 * hw::maximum_upload_decoded_bytes);
        for (unsigned i = 0; i < data.size(); ++i) data[i] = static_cast<std::uint8_t>(i * 7 + 3);
        const std::uint32_t data_address = heap + 0x10000;
        upload(data_address, data);
        const auto last_upload = sequence - 1;
        bool overlapped = false;
        for (unsigned poll = 0; poll < 2000 && !overlapped; ++poll) {
            const auto flags = simulation.read_register(1); // Refreshes the snapshot.
            std::uint32_t completed = 0;
            for (unsigned byte = 0; byte < 4; ++byte)
                completed |= static_cast<std::uint32_t>(simulation.read_register(6 + byte)) << (8 * byte);
            require((flags & 0x10) == 0, "no reply before the swap");
            overlapped = (flags & 4) != 0 && completed == last_upload;
        }
        require(overlapped, "uploads retire while PRESENT waits for vertical blank");
        std::vector<std::uint8_t> fence_token(4); hw::write_u32(fence_token, 0, 0xfe11);
        const auto fence_sequence = sequence++;
        simulation.send(hw::encode_packet(hw::Opcode::Fence, fence_sequence, fence_token));
        require(hw::read_u32(simulation.reply(hw::Opcode::Present, present_sequence), 24) == 0x0b5e,
                "overlapped PRESENT reply token");
        require(hw::read_u32(simulation.reply(hw::Opcode::Fence, fence_sequence), 24) == 0xfe11,
                "FENCE reply follows the PRESENT reply");
        require(readback(data_address, 512) == std::vector<std::uint8_t>(data.begin(), data.begin() + 512) &&
                readback(data_address + data.size() - 512, 512) ==
                    std::vector<std::uint8_t>(data.end() - 512, data.end()),
                "uploads behind a pending PRESENT");
        const auto swapped = simulation.command(hw::Opcode::GetStatus, sequence++);
        require(swapped.at(28 + 14) == 0 && hw::read_u32(swapped, 28 + 36) == 0x0b5e && (swapped.at(29) & 4) == 0,
                "overlapped PRESENT swaps the front and records its token");
        oracle.queue_present(0); oracle.vertical_blank();
        // Restore the earlier front for the recovery cases below.
        simulation.present(1, sequence++, &oracle.color(1)); oracle.queue_present(1); oracle.vertical_blank();
        std::cout << "overlapped PRESENT with uploads and a later FENCE passed\n";
    }
    simulation.phase = "idle";
    const auto before = simulation.memory.inspect_word(hw::color_buffer_base(1) + 6 * screen_width * 2);
    // Deliver a partial packet and cancel it without a memory backdoor.
    const auto partial = hw::encode_packet(hw::Opcode::GetStatus, sequence++);
    simulation.send(std::vector<std::uint8_t>(partial.begin(), partial.begin() + 9));
    simulation.recover(); sequence = 1;
    const auto recovered = simulation.command(hw::Opcode::GetStatus, sequence++);
    ++expected_epoch;
    require(hw::read_u32(recovered, 16) == expected_epoch && hw::read_u32(recovered, 30) == expected_epoch,
            "abort increments epoch and restarts host sequencing");
    require(simulation.memory.inspect_word(hw::color_buffer_base(1) + 6 * screen_width * 2) == before,
            "abort preserves external front buffer");
    // A malformed header must fault in RTL, then recover through the same pins.
    auto malformed = hw::encode_packet(hw::Opcode::GetCaps, sequence++); malformed[0] ^= 1;
    bool observed_fault = false;
    try { simulation.send(malformed); for (unsigned i = 0; i < 10000; ++i) simulation.tick(); }
    catch (const std::runtime_error&) { if (!simulation.dut.fault) throw; observed_fault = true; }
    require(observed_fault, "malformed packet faults");
    simulation.recover();
    ++expected_epoch;
    require(hw::read_u32(simulation.command(hw::Opcode::GetCaps, 1), 16) == expected_epoch, "fault recovery epoch");
    pass.target = 0; pass.color_load = LoadOp::Clear; pass.depth_load = LoadOp::Clear;
    pass.clear_color = 0x7bef; pass.primitives.clear();
    program = hw::compile_pass(pass, 2);
    simulation.send(program.bytes);
    const auto active_wait_start = simulation.cycles;
    for (;;) {
        (void)simulation.read_register(1); // Refresh a coherent out-of-band snapshot.
        if ((simulation.read_register(15) & 1) == 0) break;
        require(simulation.cycles - active_wait_start < 1000000, "pass starts before abort");
    }
    require(simulation.dut.busy, "active pass is in flight before abort");
    simulation.recover();
    const auto cancelled = simulation.command(hw::Opcode::GetStatus, 1);
    ++expected_epoch;
    if (hw::read_u32(cancelled, 16) != expected_epoch || cancelled.at(43) != 2)
        throw std::runtime_error("RTL self-test: active abort epoch=" + std::to_string(hw::read_u32(cancelled, 16)) +
                                 " validity=" + std::to_string(cancelled.at(43)));
    observed_fault = false;
    try { simulation.present(0, 2); }
    catch (const std::runtime_error&) { if (!simulation.dut.fault) throw; observed_fault = true; }
    require(observed_fault, "invalidated target cannot be presented");
    simulation.recover();
    const auto before_write_abort = simulation.command(hw::Opcode::GetStatus, 1);
    sequence = 2;
    const auto physical_writes = simulation.memory.statistics().write_commands;
    upload(heap, burst);
    simulation.wait([&] { return simulation.memory.statistics().write_commands > physical_writes; },
                    "observe an accepted upload on SDRAM pins before abort");
    simulation.recover();
    require(hw::read_u32(simulation.command(hw::Opcode::GetCaps, 1), 16) == hw::read_u32(before_write_abort, 16) + 1,
            "accepted upload drains and restarts its epoch after abort");
    for (unsigned index = 0; index < screen_width * screen_height; ++index) {
        const auto word = simulation.memory.inspect_word(hw::color_buffer_base(1) + (index & ~1u) * 2);
        require(static_cast<std::uint16_t>(word >> (16 * (index & 1u))) == oracle.front_color()[index],
                "active abort preserves every front-buffer pixel");
    }
    // Bypass the producer's own validation to prove negative extents and
    // unclipped rectangles are rejected by RTL before any SDRAM write, and
    // can recover over host pins. The base copy is one in-range pixel.
    const std::vector<std::pair<unsigned, std::uint32_t>> invalid_copies{
        {28u, 0xffffffffu}, {32u, 0xffffffffu},              // negative extents
        {12u, 0xffffffffu}, {16u, 0xffffffffu},              // negative source origin
        {20u, 0xffffffffu}, {24u, 0xffffffffu},              // negative destination origin
        {12u, 640u}, {16u, 480u}, {20u, 640u}, {24u, 480u},  // first pixel past an edge
        {12u, 2048u}, {20u, 1024u}, {24u, 512u},             // past the captured widths
        {20u, 0x80000000u}, {28u, 641u}, {32u, 481u}, {28u, 0x7fffffffu}};
    for (const auto& [field_offset, field_value] : invalid_copies) {
        hw::CopyCommand invalid_copy; invalid_copy.source = 1; invalid_copy.target = 0;
        invalid_copy.width = 1; invalid_copy.height = 1;
        auto payload = hw::encode_copy_command(invalid_copy);
        hw::write_u32(payload, field_offset, field_value);
        const auto before_bad_copy_writes = simulation.memory.statistics().write_commands;
        observed_fault = false;
        try {
            simulation.send(hw::encode_packet(hw::Opcode::CopyRect, 2, payload));
            for (unsigned edge = 0; edge < 10000; ++edge) simulation.tick();
        } catch (const std::runtime_error&) {
            if (!simulation.dut.fault) throw;
            observed_fault = true;
        }
        require(observed_fault && simulation.dut.fault_code == 4, "invalid or unclipped COPY faults in RTL");
        require(simulation.memory.statistics().write_commands == before_bad_copy_writes,
                "invalid or unclipped COPY cannot write SDRAM");
        simulation.recover();
    }
    // Submit raw descriptor mutations so the CPU encoder cannot hide a
    // streaming validator defect. Failed descriptors must never start a tile
    // store, even when an invalid field would become legal after truncation.
    struct DescriptorFaultCase {
        const char* name;
        unsigned offset;
        std::uint32_t value, fault;
        bool invalid_load = false;
    };
    const std::vector<DescriptorFaultCase> descriptor_faults{
        {"magic", 0, 0x3153504f, 6},
        {"magic before LOAD", 0, 0x3153504f, 6, true},
        {"target high bit", 4, 2, 6},
        {"target high bit before LOAD", 4, 2, 6, true},
        {"front target", 4, 1, 6},
        {"load flag reserved bit", 8, 16, 6},
        {"RGB565 upper bit", 12, 0x10000, 6},
        {"D24 upper bit", 16, 0x1000000, 6},
        {"unaligned table", 20, heap + 65, 6},
        {"table below heap", 20, heap - 4, 6},
        {"table end outside SDRAM", 20, hw::memory_bytes - 2396, 6},
        {"table high address bit", 20, hw::memory_bytes + heap, 6},
        {"tile count", 24, 299, 6},
        {"reserved word", 28, 1, 6},
        {"invalid color/depth LOAD", 8, 0, 5},
        {"invalid depth LOAD", 8, 1, 5},
        {"invalid color LOAD", 8, 2, 5},
        {"invalid color SKIP", 8, 15, 5},
    };
    for (const auto& item : descriptor_faults) {
        sequence = 1; // Each preceding soft recovery starts a fresh stream.
        std::vector<std::uint8_t> descriptor(32, 0), payload(4);
        hw::write_u32(descriptor, 0, 0x3153504e);
        hw::write_u32(descriptor, 8, item.invalid_load ? 0 : 3); // target 0; normal case clears both
        hw::write_u32(descriptor, 16, 0xffffff);
        hw::write_u32(descriptor, 20, heap + 64);
        hw::write_u32(descriptor, 24, 300);
        hw::write_u32(descriptor, item.offset, item.value);
        upload(heap, descriptor);
        (void)simulation.command(hw::Opcode::Fence, sequence++, token);
        hw::write_u32(payload, 0, heap);
        const auto before_bad_descriptor_writes = simulation.memory.statistics().write_commands;
        observed_fault = false;
        try {
            simulation.send(hw::encode_packet(hw::Opcode::SubmitPass, sequence++, payload));
            for (unsigned edge = 0; edge < 10000; ++edge) simulation.tick();
        } catch (const std::runtime_error&) {
            if (!simulation.dut.fault) throw;
            observed_fault = true;
        }
        if (!observed_fault || simulation.dut.fault_code != item.fault)
            throw std::runtime_error(std::string("RTL descriptor fault case ") + item.name +
                                     " expected category " + std::to_string(item.fault));
        require(simulation.memory.statistics().write_commands == before_bad_descriptor_writes,
                "invalid descriptor cannot write SDRAM attachments");
        simulation.recover();
    }
    std::cout << descriptor_faults.size() << " raw descriptor/LOAD fault cases passed\n";
    // These packets deliberately bypass the producer's decoder validation.
    // An accepted prefix of a bad upload may touch heap bytes, but the command
    // must fault rather than consume outside its payload, hang, or retire.
    std::vector<std::pair<std::string, std::vector<std::uint8_t>>> upload_faults;
    auto bad_upload = hw::encode_heap_upload(heap, {0x78, 0x56, 0x34, 0x12});
    bad_upload.pop_back(); upload_faults.emplace_back("truncated literal", bad_upload);
    bad_upload = hw::encode_heap_upload(heap, std::vector<std::uint8_t>(20, 0));
    bad_upload.pop_back(); upload_faults.emplace_back("missing next group descriptor", bad_upload);
    bad_upload = hw::encode_heap_upload(heap, {0}); bad_upload.push_back(0);
    upload_faults.emplace_back("trailing bytes", bad_upload);
    bad_upload = hw::encode_heap_upload(heap, {0}); bad_upload[8] |= 4;
    upload_faults.emplace_back("nonzero unused group code", bad_upload);
    for (const auto length : {0u, static_cast<unsigned>(hw::maximum_upload_decoded_bytes + 1)}) {
        bad_upload = hw::encode_heap_upload(heap, {0}); hw::write_u32(bad_upload, 4, length);
        upload_faults.emplace_back("invalid decoded count", bad_upload);
    }
    bad_upload = hw::encode_heap_upload(heap, {1, 2, 3, 4});
    hw::write_u32(bad_upload, 0, hw::memory_bytes - 1);
    upload_faults.emplace_back("decoded range outside heap", bad_upload);
    for (const auto& item : upload_faults) {
        observed_fault = false;
        try {
            simulation.send(hw::encode_packet(hw::Opcode::WriteHeap, 1, item.second));
            for (unsigned edge = 0; edge < 10000; ++edge) simulation.tick();
        } catch (const std::runtime_error&) {
            if (!simulation.dut.fault) throw;
            observed_fault = true;
        }
        if (!observed_fault || simulation.dut.fault_code != 3)
            throw std::runtime_error("RTL encoded upload fault case " + item.first + " did not fault in category3");
        simulation.recover();
    }
    // No compatibility decoder remains: the old envelope must be rejected.
    auto obsolete = hw::encode_packet(hw::Opcode::GetCaps, 1); obsolete[5] = 3;
    observed_fault = false;
    try {
        simulation.send(obsolete);
        for (unsigned edge = 0; edge < 10000; ++edge) simulation.tick();
    } catch (const std::runtime_error&) {
        if (!simulation.dut.fault) throw;
        observed_fault = true;
    }
    require(observed_fault, "obsolete0.3 envelope is rejected");
    simulation.recover();
    require(simulation.command(hw::Opcode::GetCaps, 1).at(5) == hw::protocol_minor,
            "codec and obsolete-version faults recover to sole0.4 stream");
    std::cout << upload_faults.size() << " malformed encoded-upload cases and obsolete-version rejection passed\n";
    // Depth DISCARD never writes the external depth attachment and leaves it
    // invalid, so a later depth LOAD must fault before any attachment write.
    {
        std::vector<std::uint32_t> depth_before(screen_width * screen_height);
        for (unsigned index = 0; index < depth_before.size(); ++index)
            depth_before[index] = simulation.memory.inspect_word(hw::depth_buffer_base + index * 4);
        Pass discard; discard.target = 0; discard.depth_store = StoreOp::Discard; discard.clear_color = 0x1234;
        discard.primitives.push_back(Rect{{40, 40, 200, 120}, overlay_state({250, 10, 10}), 0});
        program = hw::compile_pass(discard, 2); simulation.render(program);
        for (unsigned index = 0; index < depth_before.size(); ++index)
            require(simulation.memory.inspect_word(hw::depth_buffer_base + index * 4) == depth_before[index],
                    "depth DISCARD leaves every external depth word unchanged");
        const auto red = simulation.memory.inspect_word(hw::color_buffer_base(0) + (50 * screen_width + 50) * 2);
        const auto clear = simulation.memory.inspect_word(hw::color_buffer_base(0) + (300 * screen_width + 300) * 2);
        require((red & 0xffffu) == pack_rgb565({250, 10, 10}) && (clear & 0xffffu) == 0x1234, "DISCARD pass color");
        const auto after = simulation.command(hw::Opcode::GetStatus, program.next_sequence);
        require((after.at(43) & 4) == 0 && (after.at(43) & 1) != 0, "DISCARD invalidates depth, validates color");
        discard.depth_load = LoadOp::Load; discard.depth_store = StoreOp::Store;
        observed_fault = false;
        try {
            simulation.render(hw::compile_pass(discard, program.next_sequence + 1));
        } catch (const std::runtime_error&) {
            if (!simulation.dut.fault) throw;
            observed_fault = true;
        }
        require(observed_fault && simulation.dut.fault_code == 5, "depth LOAD after DISCARD faults");
        for (unsigned index = 0; index < depth_before.size(); ++index)
            require(simulation.memory.inspect_word(hw::depth_buffer_base + index * 4) == depth_before[index],
                    "rejected depth LOAD writes no depth word");
        simulation.recover();
    }
    std::cout << "depth DISCARD and invalid-depth LOAD cases passed\n";
    // SKIP: tiles without references keep every color and depth word; tiles
    // with references clear, draw and store as usual.
    {
        std::vector<std::uint32_t> color_before(screen_width * screen_height / 2), depth_before(screen_width * screen_height);
        for (unsigned index = 0; index < color_before.size(); ++index)
            color_before[index] = simulation.memory.inspect_word(hw::color_buffer_base(0) + index * 4);
        for (unsigned index = 0; index < depth_before.size(); ++index)
            depth_before[index] = simulation.memory.inspect_word(hw::depth_buffer_base + index * 4);
        Pass skip; skip.target = 0; skip.depth_store = StoreOp::Discard; skip.skip_empty_tiles = true;
        skip.clear_color = 0x0841;
        skip.primitives.push_back(Rect{{70, 70, 90, 90}, overlay_state({10, 250, 10}), 0});
        simulation.render(hw::compile_pass(skip, 1));
        for (unsigned index = 0; index < color_before.size(); ++index) {
            const unsigned x = (index * 2) % screen_width, y = (index * 2) / screen_width;
            const bool drawn_tile = x / 32 == 2 && y / 32 == 2;
            const auto word = simulation.memory.inspect_word(hw::color_buffer_base(0) + index * 4);
            if (!drawn_tile) require(word == color_before[index], "SKIP leaves untouched tiles unchanged");
            else for (unsigned half = 0; half < 2; ++half) {
                const unsigned px = x + half;
                const bool inside = px >= 70 && px < 90 && y >= 70 && y < 90;
                require(((word >> (16 * half)) & 0xffffu) ==
                        (inside ? pack_rgb565({10, 250, 10}) : 0x0841u), "SKIP clears and draws touched tiles");
            }
        }
        for (unsigned index = 0; index < depth_before.size(); ++index)
            require(simulation.memory.inspect_word(hw::depth_buffer_base + index * 4) == depth_before[index],
                    "SKIP with DISCARD writes no depth word");
    }
    std::cout << "SKIP untouched-tile case passed\n";
    overlap_test(simulation);
    std::cout << "RTL command/copy/LOAD/scanout/recovery self-test passed\n";
}

// Attachment-traffic benchmark. Every case is compared with the SRR oracle,
// so the timing table is also a functional regression. Times include host
// delivery of the descriptor, tile table and records through the fence.
void print_profile(const char* machine, const std::array<std::uint64_t, 256>& counts,
                   const std::map<unsigned, const char*>& names) {
    std::uint64_t total = 0;
    std::vector<std::pair<std::uint64_t, unsigned>> order;
    for (unsigned state = 0; state < counts.size(); ++state)
        if (counts[state]) { total += counts[state]; order.push_back({counts[state], state}); }
    std::sort(order.rbegin(), order.rend());
    std::cout << "    " << machine << ":";
    for (std::size_t i = 0; i < order.size() && i < 8; ++i) {
        const auto name = names.count(order[i].second) ? names.at(order[i].second) : "?";
        std::cout << ' ' << name << '(' << order[i].second << ")=" << std::fixed << std::setprecision(1)
                  << 100.0 * static_cast<double>(order[i].first) / static_cast<double>(total) << '%';
    }
    std::cout << '\n';
}

// The programs/demo_3d_engine6 frame: geometry, culling and shading as in
// its NARM source (320x240 projection drawn at 2x), RGB332 vertex colors.
Pass icosahedron_pass(float ax, float ay, float az, Bounds& box) {
    static const float ox[12] = {-6200, 6200, -6200, 6200, 0, 0, 0, 0, 10032, 10032, -10032, -10032};
    static const float oy[12] = {10032, 10032, -10032, -10032, -6200, 6200, -6200, 6200, 0, 0, 0, 0};
    static const float oz[12] = {0, 0, 0, 0, 10032, 10032, -10032, -10032, -6200, 6200, -6200, 6200};
    static const int f0[20] = {0,0,0,0,0,1,5,11,10,7,3,3,3,3,3,4,2,6,8,9};
    static const int f1[20] = {11,5,1,7,10,5,11,10,7,1,9,4,2,6,8,9,4,2,6,8};
    static const int f2[20] = {5,1,7,10,11,9,4,2,6,8,4,2,6,8,9,5,11,10,7,1};
    static const int fr[20] = {7,7,7,2,0,0,1,3,7,7,7,7,7,2,0,0,1,3,7,7};
    static const int fg[20] = {1,4,7,7,7,4,2,0,0,2,1,4,7,7,7,4,2,0,0,2};
    static const int fb[20] = {1,0,0,1,3,3,3,3,3,2,1,0,0,1,3,3,3,3,3,2};
    const auto shaded = [](int r0, int g0, int b0, float s) {
        s = s < 0 ? 0 : (s > 1 ? 1 : s);
        int r = static_cast<int>(r0 * s), g = static_cast<int>(g0 * s), b = static_cast<int>(b0 * s);
        if (s > 0.20f) { if (r0 > 0 && r < 1) r = 1; if (g0 > 0 && g < 1) g = 1; if (b0 > 0 && b < 1) b = 1; }
        return r * 32 + g * 4 + b;
    };
    const float sx_ = std::sin(ax), cx = std::cos(ax), sy_ = std::sin(ay), cy = std::cos(ay);
    const float sz_ = std::sin(az), cz = std::cos(az);
    int sx[12], sy[12], sz[12]; float bright[12];
    int x0 = 640, y0 = 480, x1 = 0, y1 = 0;
    for (int i = 0; i < 12; ++i) {
        const float x2 = ox[i] * cy + oz[i] * sy_, y2 = oy[i], z2 = oz[i] * cy - ox[i] * sy_;
        const float x3 = x2, y3 = y2 * cx - z2 * sx_, z3 = z2 * cx + y2 * sx_;
        const float x4 = x3 * cz - y3 * sz_, y4 = x3 * sz_ + y3 * cz, z4 = z3;
        float dot = (x4 * -0.58f + y4 * 0.58f + z4 * -0.57f) * 0.000084794183f;
        if (dot < 0) dot = 0;
        const float intensity = 0.28f + 0.72f * dot; bright[i] = intensity > 1 ? 1 : intensity;
        const float denom = z4 + 46000.0f;
        sx[i] = static_cast<int>(160.0f + x4 * 250.0f / denom);
        sy[i] = static_cast<int>(126.0f - y4 * 250.0f / denom);
        sz[i] = static_cast<int>(denom);
        x0 = std::min(x0, 2 * sx[i]); y0 = std::min(y0, 2 * sy[i]);
        x1 = std::max(x1, 2 * sx[i] + 1); y1 = std::max(y1, 2 * sy[i] + 1);
    }
    box = {std::max(0, x0), std::max(0, y0), std::min(640, x1), std::min(480, y1)};
    Pass pass; pass.target = 1; pass.clear_color = 0; pass.depth_store = StoreOp::Discard;
    RenderState state; state.shade = ShadeMode::Gouraud;
    for (int f = 0; f < 20; ++f) {
        const int id[3] = {f0[f], f1[f], f2[f]};
        if ((sx[id[1]] - sx[id[0]]) * (sy[id[2]] - sy[id[0]]) -
            (sy[id[1]] - sy[id[0]]) * (sx[id[2]] - sx[id[0]]) <= 0) continue;
        std::array<ScreenVertex, 3> v{};
        for (int k = 0; k < 3; ++k) {
            const int code = shaded(fr[f], fg[f], fb[f], bright[id[k]]);
            v[k].x = 2 * sx[id[k]]; v[k].y = 2 * sy[id[k]]; v[k].depth = sz[id[k]] / 16777215.0L;
            v[k].r = ((code >> 5) & 7) * 255 / 7; v[k].g = ((code >> 2) & 7) * 255 / 7;
            v[k].b = (code & 3) * 255 / 3;
        }
        if (auto triangle = setup_triangle(v, state)) pass.primitives.push_back(*triangle);
    }
    return pass;
}

// Corner triangles, strips and textured records submitted directly, so a pass
// can contain records the GPU itself must drop: culled, zero-area or fully
// scissored. Each record is listed in the tiles its corners span widened by
// `margin` tiles, which exercises the setup's window and coverage rejection.
// The oracle pass holds the triangles that draw.
struct RecordDraw {
    std::vector<std::uint8_t> bytes;
    Bounds box;
    std::vector<Primitive> drawn;
};
RecordDraw record_draw(const std::vector<TriangleSource>& sources, const RenderState& state,
                       std::vector<std::uint8_t> bytes) {
    RecordDraw result{std::move(bytes), {screen_width, screen_height, 0, 0}, {}};
    for (const auto& source : sources) {
        for (const auto& p : source.points) {
            result.box.x0 = std::min(result.box.x0, p.x / 16); result.box.x1 = std::max(result.box.x1, p.x / 16 + 1);
            result.box.y0 = std::min(result.box.y0, p.y / 16); result.box.y1 = std::max(result.box.y1, p.y / 16 + 1);
        }
        if (auto triangle = derive_triangle(source, state)) result.drawn.push_back(*triangle);
    }
    result.box = intersect(intersect(result.box, state.scissor), Bounds{});
    return result;
}
RecordDraw corner_draw(const TriangleSource& source, const RenderState& state) {
    return record_draw({source}, state, hw::encode_triangle(source, state));
}
struct RecordPass {
    hw::HostProgram program;
    Pass oracle;
    std::size_t records = 0, references = 0, record_bytes = 0;
};
RecordPass record_pass(const std::vector<RecordDraw>& draws, Pass descriptor, int margin, std::uint32_t& sequence) {
    RecordPass result;
    result.oracle = descriptor; result.oracle.primitives.clear();
    std::vector<std::uint8_t> heap;
    std::array<std::vector<std::uint32_t>, tile_count> bins;
    for (const auto& draw : draws) {
        const auto reference = hw::encode_reference(hw::heap_base + static_cast<std::uint32_t>(heap.size()), draw.bytes.size());
        heap.insert(heap.end(), draw.bytes.begin(), draw.bytes.end());
        for (const auto& primitive : draw.drawn) result.oracle.primitives.push_back(primitive);
        const int left = draw.box.x0, top = draw.box.y0, right = draw.box.x1, bottom = draw.box.y1;
        if (left >= right || top >= bottom) continue;
        for (int ty = std::max(0, top / 32 - margin); ty <= std::min(tile_rows - 1, (bottom - 1) / 32 + margin); ++ty)
            for (int tx = std::max(0, left / 32 - margin); tx <= std::min(tile_columns - 1, (right - 1) / 32 + margin); ++tx) {
                bins[ty * tile_columns + tx].push_back(reference);
                ++result.references;
            }
        ++result.records; result.record_bytes += draw.bytes.size();
    }
    std::vector<std::uint32_t> lists(tile_count, 0);
    for (int tile = 0; tile < tile_count; ++tile) {
        if (bins[tile].empty()) continue;
        lists[tile] = hw::heap_base + static_cast<std::uint32_t>(heap.size());
        for (const auto reference : bins[tile]) {
            heap.resize(heap.size() + 4); hw::write_u32(heap, heap.size() - 4, reference);
        }
    }
    const auto table = hw::heap_base + static_cast<std::uint32_t>(heap.size());
    heap.resize(heap.size() + tile_count * hw::tile_entry_bytes);
    for (int tile = 0; tile < tile_count; ++tile) {
        hw::write_u32(heap, table - hw::heap_base + tile * 8, lists[tile]);
        hw::write_u32(heap, table - hw::heap_base + tile * 8 + 4, static_cast<std::uint32_t>(bins[tile].size()));
    }
    const auto descriptor_address = hw::heap_base + static_cast<std::uint32_t>(heap.size());
    const auto encoded = hw::encode_pass_descriptor({descriptor.target, descriptor.color_load, descriptor.depth_load,
        descriptor.clear_color, descriptor.clear_depth, table, descriptor.depth_store, descriptor.skip_empty_tiles});
    heap.insert(heap.end(), encoded.begin(), encoded.end());
    auto& program = result.program;
    const auto append = [&](hw::Opcode opcode, const std::vector<std::uint8_t>& payload) {
        const auto packet = hw::encode_packet(opcode, sequence++, payload);
        program.bytes.insert(program.bytes.end(), packet.begin(), packet.end());
    };
    for (std::size_t offset = 0; offset < heap.size(); offset += hw::maximum_upload_decoded_bytes) {
        const auto length = std::min(hw::maximum_upload_decoded_bytes, heap.size() - offset);
        append(hw::Opcode::WriteHeap, hw::encode_heap_upload(hw::heap_base + static_cast<std::uint32_t>(offset),
            std::vector<std::uint8_t>(heap.begin() + offset, heap.begin() + offset + length)));
    }
    std::vector<std::uint8_t> payload(4);
    hw::write_u32(payload, 0, descriptor_address); append(hw::Opcode::SubmitPass, payload);
    program.fence_sequence = program.fence_token = sequence;
    hw::write_u32(payload, 0, program.fence_token); append(hw::Opcode::Fence, payload);
    program.next_sequence = sequence;
    return result;
}

// A close-up: a coarse faceted sphere (subdivision `level`) of screen radius
// `radius` around (cx, cy), seen in perspective, as flat corner triangles.
// Like the draw SDK, the CPU drops back faces before binning; the cull bit
// stays set. Large facets cross many tiles, as when the camera nears a model.
std::vector<RecordDraw> sphere_triangles(int level, float cx, float cy, float radius, float distance) {
    std::vector<std::array<float, 3>> v{{-1, 1.618f, 0}, {1, 1.618f, 0}, {-1, -1.618f, 0}, {1, -1.618f, 0},
        {0, -1, 1.618f}, {0, 1, 1.618f}, {0, -1, -1.618f}, {0, 1, -1.618f},
        {1.618f, 0, -1}, {1.618f, 0, 1}, {-1.618f, 0, -1}, {-1.618f, 0, 1}};
    std::vector<std::array<int, 3>> faces{{0,11,5},{0,5,1},{0,1,7},{0,7,10},{0,10,11},{1,5,9},{5,11,4},
        {11,10,2},{10,7,6},{7,1,8},{3,9,4},{3,4,2},{3,2,6},{3,6,8},{3,8,9},{4,9,5},{2,4,11},{6,2,10},
        {8,6,7},{9,8,1}};
    const auto unit = [](std::array<float, 3> p) {
        const float l = std::sqrt(p[0] * p[0] + p[1] * p[1] + p[2] * p[2]);
        return std::array<float, 3>{p[0] / l, p[1] / l, p[2] / l};
    };
    for (auto& p : v) p = unit(p);
    for (int s = 0; s < level; ++s) {
        std::vector<std::array<int, 3>> next;
        for (const auto& f : faces) {
            int m[3];
            for (int k = 0; k < 3; ++k) {
                const auto& a = v[f[k]]; const auto& b = v[f[(k + 1) % 3]];
                v.push_back(unit({a[0] + b[0], a[1] + b[1], a[2] + b[2]})); m[k] = static_cast<int>(v.size()) - 1;
            }
            next.push_back({f[0], m[0], m[2]}); next.push_back({f[1], m[1], m[0]});
            next.push_back({f[2], m[2], m[1]}); next.push_back({m[0], m[1], m[2]});
        }
        faces = next;
    }
    // Perspective: the sphere's centre at `distance` radii; its silhouette
    // spans about `radius` pixels.
    const float focal = radius * std::sqrt(distance * distance - 1.0f);
    std::vector<RecordDraw> result;
    for (std::size_t f = 0; f < faces.size(); ++f) {
        TriangleSource source; source.cull_negative = true;
        for (int k = 0; k < 3; ++k) {
            const auto& p = v[faces[f][k]];
            const float z = distance + p[2];
            source.points[k].x = static_cast<int>(std::lround((cx + focal * p[0] / z) * 16.0f));
            source.points[k].y = static_cast<int>(std::lround((cy - focal * p[1] / z) * 16.0f));
            source.depth[k] = static_cast<std::uint32_t>(z / (distance + 2.0f) * 16777215.0f) << 8;
        }
        bool fits = true;
        for (const auto& p : source.points) fits = fits && p.x >= 0 && p.x <= maximum_point && p.y >= 0 && p.y <= maximum_point;
        // Visible from the camera when the facet's outward direction (its
        // centroid) points toward it: c.z < -1/distance.
        const float cz = (v[faces[f][0]][2] + v[faces[f][1]][2] + v[faces[f][2]][2]) / 3.0f;
        if (!fits || cz >= -1.0f / distance) continue;
        const auto signed_area = [&] {
            const auto& a = source.points[0]; const auto& b = source.points[1]; const auto& c = source.points[2];
            return static_cast<long long>(b.x - a.x) * (c.y - a.y) - static_cast<long long>(b.y - a.y) * (c.x - a.x);
        };
        // Front faces get the GPU's positive winding.
        if (signed_area() < 0) { std::swap(source.points[1], source.points[2]); std::swap(source.depth[1], source.depth[2]); }
        if (signed_area() <= 0) continue;
        RenderState render;
        render.color = {static_cast<std::uint8_t>(60 + (f * 53) % 190), static_cast<std::uint8_t>(40 + (f * 97) % 200),
                        static_cast<std::uint8_t>(80 + (f * 31) % 170)};
        render.depth_test = render.depth_write = true;
        result.push_back(corner_draw(source, render));
    }
    return result;
}

// Random records: flat, Gouraud and textured triangles and strips; large,
// small and sliver shapes, both windings, some culled, zero-area and
// screen-edge cases, depth-tested with mixed flags and functions.
std::vector<RecordDraw> random_records(unsigned seed, unsigned count, const std::shared_ptr<Image>& image,
                                       const hw::TextureDescriptor& descriptor, bool effects = false) {
    std::uint64_t state = seed * 0x9e3779b97f4a7c15ull + 1;
    const auto next = [&state](std::uint32_t bound) {
        state = state * 6364136223846793005ull + 1442695040888963407ull;
        return static_cast<std::uint32_t>((state >> 33) % bound);
    };
    std::vector<RecordDraw> result;
    for (unsigned i = 0; i < count; ++i) {
        hw::TriangleStrip strip;
        const int shape = static_cast<int>(next(6));
        const int cx = static_cast<int>(next(10241)), cy = static_cast<int>(next(7681));
        const int reach = shape == 0 ? 10240 : (shape == 1 ? 2000 : (shape == 2 ? 300 : 40));
        // Positions use the whole field, including the guard band beyond the
        // right and bottom viewport edges.
        for (auto& p : strip.points) {
            p.x = std::clamp(cx + static_cast<int>(next(2 * reach + 1)) - reach, 0, maximum_point);
            p.y = std::clamp(cy + static_cast<int>(next(2 * reach + 1)) - reach, 0, maximum_point);
        }
        if (shape == 4) { // Long sliver.
            strip.points[1] = {static_cast<int>(next(10241)), static_cast<int>(next(7681))};
            strip.points[2] = {strip.points[1].x + 3, strip.points[1].y + 1};
        }
        if (shape == 5) strip.points[2] = strip.points[1]; // Zero area.
        for (auto& z : strip.depth) z = (next(65536) << 16) | next(65536);
        if (i % 3 == 0) { // Nearly flat depth, the common case.
            const std::uint32_t base = next(0xff000000u);
            for (auto& z : strip.depth) z = base + next(1u << 20);
        }
        for (auto& c : strip.colors)
            c = {static_cast<std::uint8_t>(next(256)), static_cast<std::uint8_t>(next(256)), static_cast<std::uint8_t>(next(256))};
        strip.cull_negative = next(3) == 0;
        RenderState render;
        if (next(4) == 0) { // A scissor rectangle inside or across the triangle.
            const int x = static_cast<int>(next(640)), y = static_cast<int>(next(480));
            render.scissor = {x, y, x + static_cast<int>(next(641 - x)), y + static_cast<int>(next(481 - y))};
        }
        render.color = {static_cast<std::uint8_t>(next(256)), static_cast<std::uint8_t>(next(256)),
                        static_cast<std::uint8_t>(next(256))};
        render.depth_func = static_cast<DepthFunc>(next(3));
        render.color_write = next(8) != 0; render.depth_test = next(6) != 0; render.depth_write = next(6) != 0;
        render.shade = static_cast<ShadeMode>(next(5));
        std::optional<hw::TextureDescriptor> texture;
        if (render.shade == ShadeMode::TextureReplace || render.shade == ShadeMode::TextureFlatModulate ||
            render.shade == ShadeMode::TextureGouraudModulate) {
            texture = descriptor; render.texture = image;
            render.address_u = next(2) ? AddressMode::Repeat : AddressMode::Clamp;
            render.address_v = next(2) ? AddressMode::Repeat : AddressMode::Clamp;
            if (next(2)) render.color_key = image->at(0, 0);
        }
        if (effects) {
            render.blend = static_cast<Blend>(next(4)); render.opacity = next(opacity_max + 1);
            if (next(2)) render.added_color = {static_cast<std::uint8_t>(next(256)), static_cast<std::uint8_t>(next(256)),
                                               static_cast<std::uint8_t>(next(256))};
            for (auto& amount : strip.added) amount = static_cast<std::uint8_t>(next(256));
            if (i % 4 == 0) { // A rectangle, line or sprite instead.
                auto flat = render; flat.shade = ShadeMode::Flat; flat.texture.reset(); flat.color_key.reset();
                const Point a{cx % 640, cy % 480}, b{static_cast<int>(next(640)), static_cast<int>(next(480))};
                const std::uint32_t depth = next(1u << 24);
                const auto kind = next(3);
                Primitive primitive = Line{a, b, flat, depth};
                if (kind == 1) primitive = Rect{{a.x, a.y, a.x + 1 + static_cast<int>(next(200)), a.y + 1 + static_cast<int>(next(90))}, flat, depth};
                if (kind == 2) {
                    flat.texture = image; flat.shade = next(2) ? ShadeMode::TextureReplace : ShadeMode::TextureFlatModulate;
                    primitive = Sprite{{a.x, a.y, a.x + 32, a.y + 16}, 0, 0, flat, depth};
                }
                const auto box = primitive_bounds(primitive);
                result.push_back({hw::encode_record(primitive, kind == 2 ? std::optional(descriptor) : std::nullopt), box,
                                  box.empty() ? std::vector<Primitive>{} : std::vector<Primitive>{primitive}});
                continue;
            }
        }
        bool pair = next(3) == 0;
        if (texture) {
            // Planes from three projected corners. A strip's fourth corner
            // completes the parallelogram, where the same planes stay in range.
            std::array<ScreenVertex, 3> corners{};
            for (unsigned k = 0; k < 3; ++k) {
                strip.points[k] = {std::min(strip.points[k].x, 10240), std::min(strip.points[k].y, 7680)};
                corners[k].x = strip.points[k].x / 16.0L; corners[k].y = strip.points[k].y / 16.0L;
                corners[k].depth = (300 + next(300)) / 1000.0L; corners[k].w = 10.0L / (10 + next(5));
                corners[k].u = static_cast<int>(next(97)) - 32; corners[k].v = static_cast<int>(next(65)) - 24;
            }
            auto corner_state = render; corner_state.scissor = Bounds{};
            std::optional<Triangle> triangle;
            try { triangle = setup_triangle(corners, corner_state); }
            catch (const std::overflow_error&) {} // A sliver too steep for plane words.
            if (!triangle) continue;
            strip.depth_plane = triangle->source.depth_plane;
            strip.q = triangle->source.q; strip.u = triangle->source.u; strip.v = triangle->source.v;
            const auto& p = strip.points;
            strip.points[3] = {p[1].x + p[2].x - p[0].x, p[1].y + p[2].y - p[0].y};
            pair = pair && p[3].x >= 0 && p[3].x <= maximum_point && p[3].y >= 0 && p[3].y <= maximum_point;
        }
        if (pair) {
            const auto halves = hw::split_strip(strip);
            result.push_back(record_draw({halves[0], halves[1]}, render, hw::encode_strip(strip, render, texture)));
        } else {
            TriangleSource source;
            for (unsigned k = 0; k < 3; ++k) {
                source.points[k] = strip.points[k]; source.depth[k] = strip.depth[k]; source.colors[k] = strip.colors[k];
                source.added[k] = strip.added[k];
            }
            source.depth_plane = strip.depth_plane; source.q = strip.q; source.u = strip.u; source.v = strip.v;
            source.cull_negative = strip.cull_negative;
            result.push_back(record_draw({source}, render, hw::encode_triangle(source, render, texture)));
        }
    }
    return result;
}

// Blending and added color of the whole GPU against the oracle, over cleared
// and over loaded pixels, with exact and one-tile-too-large binning.
void effects_test(Simulation& simulation) {
    auto image = std::make_shared<Image>(32, 16, 64);
    for (int y = 0; y < 16; ++y) for (int x = 0; x < 32; ++x)
        image->at(x, y) = (x ^ y) & 4 ? static_cast<std::uint16_t>(x * 1931 + y * 7919 + 77) : std::uint16_t{0x4d2};
    const hw::TextureDescriptor descriptor{hw::memory_bytes - 4096, 32, 16, 64};
    std::vector<std::uint8_t> texels(16 * 64);
    for (int y = 0; y < 16; ++y) for (int x = 0; x < 32; ++x) hw::write_u16(texels, y * 64 + x * 2, image->at(x, y));
    std::uint32_t sequence = 1;
    for (std::size_t offset = 0; offset < texels.size(); offset += 512)
        simulation.send(hw::encode_packet(hw::Opcode::WriteHeap, sequence++, hw::encode_heap_upload(
            descriptor.base + static_cast<std::uint32_t>(offset),
            std::vector<std::uint8_t>(texels.begin() + offset, texels.begin() + offset + 512))));
    Renderer oracle;
    for (const int round : {0, 1, 2}) {
        Pass pass; pass.target = 1; pass.clear_color = 0x7a51;
        if (round != 0) pass.color_load = pass.depth_load = LoadOp::Load;
        auto records = record_pass(random_records(round + 31, 250, image, descriptor, true), pass, round == 1 ? 1 : 0, sequence);
        simulation.render(records.program);
        oracle.render(records.oracle, RenderMode::Monolithic); simulation.compare(oracle);
        std::cout << "PASS effects round " << round << ": " << records.records << " blended records, " << records.references
                  << " references match the oracle\n";
    }
}

void benchmark(Simulation& simulation, const std::string& stats, bool profile) {
    Renderer oracle;
    std::uint32_t sequence = 1;
    std::vector<std::uint8_t> token(4); hw::write_u32(token, 0, 0xbe7c);
    std::string rows;
    const std::map<unsigned, const char*> core_names{
        {4, "IDLE"}, {5, "CAPTURE_REQ"}, {6, "CAPTURE_WAIT"}, {8, "UPLOAD_PREP"}, {9, "UPLOAD_CMD"},
        {10, "UPLOAD_NEXT"}, {11, "UPLOAD_EMIT"}, {12, "UPLOAD_WORD"}, {13, "UPLOAD_DONE"},
        {17, "ENTRY_CMD"}, {18, "ENTRY_DATA"}, {19, "ENTRY_DONE"}, {20, "TILE_INIT"},
        {21, "LOAD_CMD"}, {22, "LOAD_DATA"}, {23, "LOAD_DONE"}, {25, "REF_BUFFER"}, {28, "REF_CMD"}, {29, "REF_DATA"},
        {30, "REF_DONE"}, {31, "RECORD_CMD"}, {32, "RECORD_DATA"}, {33, "RECORD_DONE"},
        {34, "DRAW_START"}, {36, "STORE_CMD"}, {24, "PASS_DRAIN"}, {79, "SETUP"}, {44, "REPLY"},
        {53, "COPY_READ_CMD"}, {54, "COPY_READ_DATA"}, {55, "COPY_READ_DONE"},
        {58, "COPY_WRITE_CMD"}, {59, "COPY_WRITE_DATA"}, {60, "COPY_WRITE_DONE"},
        {63, "UPLOAD_STAGE_LOW"}, {64, "UPLOAD_STAGE_HIGH"}, {71, "UPLOAD_STAGE_MASK"},
        {73, "UPLOAD_HEADER_REQ"}, {74, "UPLOAD_HEADER_WAIT"}, {76, "UPLOAD_CODE_REQ"}, {77, "UPLOAD_CODE_WAIT"}};
    const std::map<unsigned, const char*> memory_names{
        {9, "IDLE"}, {10, "ACTIVE"}, {18, "REFRESH_WAIT"},
        {19, "REFRESH_PRE_WAIT"}, {20, "REFRESH_COMMAND"}, {21, "REFRESH_RECOVERY"}, {22, "CHECK_REQUEST"}};
    const std::map<unsigned, const char*> tile_names{
        {0, "IDLE"}, {1, "START"}, {2, "SEED_CAPTURE"}, {3, "CONFIG"}, {8, "RASTER"},
        {9, "ROW_SKIP"}, {10, "RASTER_SKIP4"}, {11, "DRAIN"}, {12, "FAILED"}};
    const auto begin_case = [&] {
        simulation.profiling = profile;
        simulation.core_states.fill(0); simulation.memory_states.fill(0); simulation.tile_states.fill(0);
        simulation.raster_cycles.fill(0);
    };
    const auto record = [&](const char* name, std::uint64_t cycles) {
        const double ms = static_cast<double>(cycles) * 1000.0 / kBenchClockHz;
        std::cout << std::left << std::setw(52) << name << std::right << std::setw(12) << cycles
                  << " cycles " << std::fixed << std::setprecision(2) << std::setw(9) << ms << " ms at "
                  << kBenchClockHz / 1e6 << " MHz\n";
        if (profile) {
            print_profile("core", simulation.core_states, core_names);
            print_profile("sdram", simulation.memory_states, memory_names);
            print_profile("tile", simulation.tile_states, tile_names);
            const auto& r = simulation.raster_cycles;
            std::cout << "    raster: covered=" << r[0] << " empty=" << r[1] << " texture_stall=" << r[2] << std::endl;
        }
        begin_case();
        if (!rows.empty()) rows += ",\n";
        rows += "    {\"case\": \"" + std::string(name) + "\", \"core_cycles\": " + std::to_string(cycles) + "}";
    };
    const auto run_pass = [&](const char* name, const Pass& pass) {
        const auto program = hw::compile_pass(pass, sequence); sequence = program.next_sequence;
        simulation.render(program);
        oracle.render(pass, RenderMode::Monolithic); simulation.compare(oracle);
        record(name, simulation.last_submission_cycles);
    };
    // A file-manager-like 2D frame: background, panels, list rows, labels.
    const auto ui_primitives = [] {
        std::vector<Primitive> result;
        result.push_back(Rect{{0, 0, 640, 480}, overlay_state({16, 24, 48}), 0});
        result.push_back(Rect{{0, 0, 640, 24}, overlay_state({40, 80, 160}), 0});
        result.push_back(Rect{{8, 32, 632, 440}, overlay_state({220, 220, 220}), 0});
        for (int row = 0; row < 32; ++row) {
            const int y = 36 + row * 12;
            if (row % 2) result.push_back(Rect{{10, y, 630, y + 12}, overlay_state({200, 200, 210}), 0});
            for (int word = 0; word < 4; ++word) {
                const int x = 16 + word * 150 + (row * 7) % 30;
                result.push_back(Rect{{x, y + 2, x + 40 + (row * 13 + word * 17) % 80, y + 10},
                                      overlay_state({20, 20, 20}), 0});
            }
        }
        result.push_back(Rect{{0, 448, 640, 480}, overlay_state({40, 80, 160}), 0});
        return result;
    };
    begin_case();
    Pass pass; pass.target = 1;
    run_pass("warm-up: empty, clear color and depth", pass);
    run_pass("empty pass, clear color and depth", pass);
    pass.color_load = LoadOp::Load;
    run_pass("empty pass, load color, clear depth", pass);
    pass.depth_load = LoadOp::Load;
    run_pass("empty pass, load color and depth", pass);
    hw::CopyCommand copy; copy.source = 0; copy.target = 1; copy.width = 640; copy.height = 480;
    {
        const auto start = simulation.cycles;
        simulation.send(hw::encode_packet(hw::Opcode::CopyRect, sequence++, hw::encode_copy_command(copy)));
        (void)simulation.command(hw::Opcode::Fence, sequence++, token);
        oracle.copy_rect(0, 1, {0, 0}, {0, 0}, 640, 480, RenderMode::Monolithic);
        simulation.compare(oracle);
        record("full-screen front-to-back copy", simulation.cycles - start);
    }
    pass = Pass{}; pass.target = 1; pass.primitives = ui_primitives();
    run_pass("UI frame (148 rects), clear color and depth", pass);
    pass.color_load = LoadOp::Load; pass.depth_load = LoadOp::Load;
    pass.primitives = {Rect{{300, 200, 306, 209}, overlay_state({255, 255, 255}), 0}};
    run_pass("pointer-sized update, load color and depth", pass);
    // 2D passes: depth is cleared in tile RAM and DISCARDed.
    pass = Pass{}; pass.target = 1; pass.depth_store = StoreOp::Discard;
    run_pass("empty pass, clear color, discard depth", pass);
    pass.primitives = ui_primitives();
    run_pass("UI frame (148 rects), clear color, discard depth", pass);
    pass.color_load = LoadOp::Load;
    pass.primitives = {Rect{{300, 200, 306, 209}, overlay_state({255, 255, 255}), 0}};
    run_pass("pointer-sized update, load color, discard depth", pass);
    pass.primitives.clear();
    run_pass("empty pass, load color, discard depth", pass);
    run_pass("showcase scene frame (t=1.2)", make_demo_pass(DemoScene::Showcase, 1, 1.2L));
    run_pass("overdraw scene frame (t=1.2)", make_demo_pass(DemoScene::Overdraw, 1, 1.2L));
    // demo_3d_engine6: a Gouraud, depth-tested icosahedron, CPU back-face
    // culled. Frame A uses the SDK's full clear; frame B, the next pose into
    // the same buffer, uses SKIP and lists only the tiles drawn now or in A.
    // The oracle comparison proves B equals a full clear.
    Bounds frame_a_box{};
    run_pass("icosahedron frame, full clear (SDK flags 7)", icosahedron_pass(0.42f, 0.75f, 0.18f, frame_a_box));
    {
        Bounds frame_b_box{};
        auto pass_b = icosahedron_pass(0.62f, 0.95f, 0.30f, frame_b_box);
        pass_b.skip_empty_tiles = true;
        RenderState marker = overlay_state({0, 0, 0});
        marker.scissor = {0, 0, 0, 0}; marker.depth_test = false; marker.depth_write = false;
        pass_b.primitives.push_back(Rect{frame_a_box, marker, 0});
        run_pass("icosahedron next frame, SKIP + dirty tiles (flags 15)", pass_b);
    }
    // Random records, checked against the oracle: first exactly binned, then
    // listed one tile beyond their bounds so the setup must reject windows
    // and uncovered tiles itself.
    {
        auto image = std::make_shared<Image>(32, 16, 64);
        for (int y = 0; y < 16; ++y) for (int x = 0; x < 32; ++x)
            image->at(x, y) = (x ^ y) & 4 ? static_cast<std::uint16_t>(x * 1931 + y * 7919 + 77) : std::uint16_t{0x4d2};
        const hw::TextureDescriptor descriptor{hw::memory_bytes - 4096, 32, 16, 64};
        std::vector<std::uint8_t> texels(16 * 64);
        for (int y = 0; y < 16; ++y) for (int x = 0; x < 32; ++x) hw::write_u16(texels, y * 64 + x * 2, image->at(x, y));
        for (std::size_t offset = 0; offset < texels.size(); offset += 512)
            simulation.send(hw::encode_packet(hw::Opcode::WriteHeap, sequence++, hw::encode_heap_upload(
                descriptor.base + static_cast<std::uint32_t>(offset),
                std::vector<std::uint8_t>(texels.begin() + offset, texels.begin() + offset + 512))));
        for (const int margin : {0, 1}) {
            Pass pass; pass.target = 1; pass.clear_color = 0x18e3;
            auto records = record_pass(random_records(margin + 11, 400, image, descriptor), pass, margin, sequence);
            simulation.render(records.program);
            oracle.render(records.oracle, RenderMode::Monolithic); simulation.compare(oracle);
            const std::string name = "400 random records, " + std::to_string(records.references) +
                " refs, margin " + std::to_string(margin);
            record(name.c_str(), simulation.last_submission_cycles);
        }
    }
    {
        // A flat icosahedron as corner records: the setup's own orientation
        // and back-face culling replace the CPU's.
        Bounds box{};
        const auto gouraud = icosahedron_pass(0.42f, 0.75f, 0.18f, box);
        std::vector<RecordDraw> faces;
        for (const auto& primitive : gouraud.primitives) {
            auto source = std::get<Triangle>(primitive).source; source.cull_negative = true;
            RenderState state = overlay_state({200, 120, 40}); state.depth_test = state.depth_write = true;
            // Submit every other face reversed: culling must drop exactly those.
            faces.push_back(corner_draw(source, state));
            std::swap(source.points[0], source.points[1]); std::swap(source.depth[0], source.depth[1]);
            faces.push_back(corner_draw(source, state));
        }
        Pass pass; pass.target = 1; pass.depth_store = StoreOp::Discard;
        auto records = record_pass(faces, pass, 0, sequence);
        if (records.oracle.primitives.size() != gouraud.primitives.size()) throw std::runtime_error("culling expectation");
        simulation.render(records.program);
        oracle.render(records.oracle, RenderMode::Monolithic); simulation.compare(oracle);
        record("icosahedron, flat corner records with GPU culling", simulation.last_submission_cycles);
    }
    {
        // Close-up: a coarse sphere filling most of the screen, in front of a
        // finer one it partly hides. Large facets span many tiles each.
        auto faces = sphere_triangles(1, 300.0f, 250.0f, 230.0f, 2.2f);
        const auto back = sphere_triangles(2, 470.0f, 210.0f, 160.0f, 4.0f);
        faces.insert(faces.end(), back.begin(), back.end());
        Pass pass; pass.target = 1; pass.depth_store = StoreOp::Discard;
        auto records = record_pass(faces, pass, 0, sequence);
        simulation.render(records.program);
        oracle.render(records.oracle, RenderMode::Monolithic); simulation.compare(oracle);
        const std::string name = "close-up spheres, " + std::to_string(records.records) + " corner records, " +
            std::to_string(records.references) + " refs";
        record(name.c_str(), simulation.last_submission_cycles);
    }
    const std::string report = "{\n  \"profile\": \"N20K-RTL-BENCH-1\",\n  \"clock_hz\": " + std::to_string(kBenchClockHz) + ",\n"
        "  \"scanout_underflows\": " + std::to_string(simulation.scanout_underflows()) +
        ",\n  \"cases\": [\n" + rows + "\n  ]\n}\n";
    if (!stats.empty()) { std::ofstream out(stats); if (!out) throw std::runtime_error("cannot write statistics"); out << report; }
}

#ifdef NANO_GPU_RTL_SDL
class Presenter {
public:
    Presenter() {
        if (SDL_Init(SDL_INIT_VIDEO) != 0) throw std::runtime_error(SDL_GetError());
        window = SDL_CreateWindow("Nano 20K | RTL / Verilator", SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED,
                                  1280, 960, SDL_WINDOW_RESIZABLE);
        if (!window) throw std::runtime_error(SDL_GetError());
        renderer = SDL_CreateRenderer(window, -1, SDL_RENDERER_ACCELERATED | SDL_RENDERER_PRESENTVSYNC);
        if (!renderer) renderer = SDL_CreateRenderer(window, -1, SDL_RENDERER_SOFTWARE);
        if (!renderer || SDL_RenderSetLogicalSize(renderer, screen_width, screen_height)) throw std::runtime_error(SDL_GetError());
        texture = SDL_CreateTexture(renderer, SDL_PIXELFORMAT_RGB565, SDL_TEXTUREACCESS_STREAMING, screen_width, screen_height);
        if (!texture) throw std::runtime_error(SDL_GetError());
    }
    ~Presenter() { SDL_DestroyTexture(texture); SDL_DestroyRenderer(renderer); SDL_DestroyWindow(window); SDL_Quit(); }
    bool events() {
        SDL_Event event;
        while (SDL_PollEvent(&event)) if (event.type == SDL_QUIT ||
            (event.type == SDL_KEYDOWN && (event.key.keysym.sym == SDLK_ESCAPE || event.key.keysym.sym == SDLK_q))) return false;
        return true;
    }
    void show(const std::vector<std::uint16_t>& pixels) {
        if (SDL_UpdateTexture(texture, nullptr, pixels.data(), screen_width * 2) || SDL_RenderClear(renderer) ||
            SDL_RenderCopy(renderer, texture, nullptr, nullptr)) throw std::runtime_error(SDL_GetError());
        SDL_RenderPresent(renderer);
    }
private:
    SDL_Window* window = nullptr; SDL_Renderer* renderer = nullptr; SDL_Texture* texture = nullptr;
};
#endif

void ppm(const std::string& path, const std::vector<std::uint16_t>& image) {
    std::ofstream out(path, std::ios::binary);
    if (!out) throw std::runtime_error("cannot open output " + path);
    out << "P6\n640 480\n255\n";
    for (auto pixel : image) {
        const auto color = expand_rgb565(pixel);
        out.put(static_cast<char>(color.r)); out.put(static_cast<char>(color.g)); out.put(static_cast<char>(color.b));
    }
}

} // namespace

int main(int argc, char** argv) {
    try {
        const auto options = parse(argc, argv);
#ifdef NANO_GPU_RTL_SDL
        std::unique_ptr<Presenter> presenter;
        if (!options.headless) presenter = std::make_unique<Presenter>();
#else
        if (!options.headless) throw std::runtime_error("built without SDL2; use --headless or rebuild with SDL2 development files");
#endif
        Simulation simulation(options.trace, options.scanout_log); Renderer oracle;
        if (options.self_test) {
            self_test(simulation);
            Simulation fresh{""}; effects_test(fresh);
            return 0;
        }
        if (options.benchmark) { benchmark(simulation, options.stats, options.profile); return 0; }
#ifdef NANO_GPU_RTL_SDL
        if (presenter) simulation.pump = [&] {
            if (!presenter->events()) throw WindowClosed{};
            presenter->show(simulation.display);
        };
#endif
        hw::HostPassCompiler host;
        std::uint32_t sequence = 1; int target = 1; unsigned frames = 0;
        std::uint64_t texture_upload_bytes = 0;
        unsigned texture_upload_frames = 0;
        auto time = options.time;
        const auto start = std::chrono::steady_clock::now();
        while (options.frames == 0 || frames < options.frames) {
#ifdef NANO_GPU_RTL_SDL
            if (presenter && !presenter->events()) break;
#endif
            const auto pass = make_demo_pass(options.scene, target, time);
            const auto program = host.compile(pass, sequence);
            sequence = program.next_sequence;
            simulation.render(program);
            host.complete();
            texture_upload_bytes += program.texture_upload_bytes;
            if (program.texture_upload_bytes) ++texture_upload_frames;
            if (options.verify) { oracle.render(pass, RenderMode::Monolithic); simulation.compare(oracle); }
            simulation.present(target, sequence++, options.verify ? &oracle.color(target) : nullptr);
            if (options.verify) {
                oracle.queue_present(target); oracle.vertical_blank();
                if (simulation.display != oracle.front_color()) throw std::runtime_error("actual RTL scanout differs from the SRR oracle");
            }
#ifdef NANO_GPU_RTL_SDL
            if (presenter) presenter->show(simulation.display);
#endif
            ++frames; target = 1 - target; time += options.step;
        }
        const auto wall = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
        const auto underflows = simulation.scanout_underflows();
        std::string report = "{\n  \"profile\": \"N20K-RTL-SIM-0.1\",\n  \"backend\": \"verilator\",\n"
            "  \"cpp_device_backends_linked\": false,\n  \"whole_gpu_fit_qualified\": false,\n  \"frames\": " + std::to_string(frames) +
            ",\n  \"verified\": " + (options.verify ? "true" : "false") +
            ",\n  \"texture_upload_bytes\": " + std::to_string(texture_upload_bytes) +
            ",\n  \"texture_upload_frames\": " + std::to_string(texture_upload_frames) +
            ",\n  \"core_cycles\": " + std::to_string(simulation.cycles) +
            ",\n  \"last_submission_cycles\": " + std::to_string(simulation.last_submission_cycles) +
            ",\n  \"checked_scanout_frames\": " + std::to_string(simulation.checked_scanout_frames) +
            ",\n  \"black_scanout_frames_including_startup\": " + std::to_string(simulation.black_scanout_frames) +
            ",\n  \"scanout_underflows\": " + std::to_string(underflows) +
            ",\n  \"wall_seconds_excluding_boot\": " + std::to_string(wall) +
            ",\n  \"color_fnv1a64\": \"" + hash_string(simulation.display) + "\",\n  \"sdram_refreshes\": " +
            std::to_string(simulation.memory.statistics().refreshes) + "\n}\n";
        std::cout << report;
        if (!options.stats.empty()) { std::ofstream out(options.stats); if (!out) throw std::runtime_error("cannot write statistics"); out << report; }
        if (!options.output.empty()) ppm(options.output, simulation.display);
        return 0;
    } catch (const WindowClosed&) { return 0; }
    catch (const std::exception& error) { std::cerr << "nano-gpu-rtl: " << error.what() << '\n'; return 1; }
}
