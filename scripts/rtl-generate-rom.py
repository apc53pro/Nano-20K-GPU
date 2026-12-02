#!/usr/bin/env python3
"""Generate the two explicitly configured native seed-ROM banks (four 16-bit images)."""
import argparse
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    lines = ["// Generated from the checked reciprocal_seed_*.hex files.",
             "module nano_uv_seed_rom(input clk,input reset,input enable,input [7:0] address,",
             "output [15:0] base0,base1,base2,gradient);", "`ifdef SYNTHESIS"]
    images = []
    for bank in range(4):
        path = ROOT / "rtl/generated" / f"reciprocal_seed_{bank}.hex"
        words = [int(value, 16) for value in path.read_text().split()]
        if len(words) != 256 or any(not 0 <= word <= 65535 for word in words):
            raise ValueError(f"invalid seed image: {path}")
        images.append(words)
    # Two native 512x32 banks hold all four 16-bit images: {base1,base0} and
    # {gradient,base2}. Entry i is word i; the upper 256 words stay zero.
    for bank, (low, high) in enumerate(((0, 1), (2, 3))):
        words = [images[low][i] | (images[high][i] << 16) for i in range(256)] + [0] * 256
        lines += [f"wire [31:0] data{bank};", "SDPB #(",
                  ".READ_MODE(1'b0),.BIT_WIDTH_0(32),.BIT_WIDTH_1(32),",
                  ".BLK_SEL_0(3'b0),.BLK_SEL_1(3'b0),.RESET_MODE(\"SYNC\"),"]
        for chunk in range(64):
            value = sum(words[8 * chunk + i] << (32 * i) for i in range(8))
            comma = "," if chunk != 63 else ""
            lines.append(f".INIT_RAM_{chunk:02X}(256'h{value:064x}){comma}")
        lines += [f") bank{bank}(.CLKA(clk),.CLKB(clk),.CEA(1'b0),.CEB(enable|reset),",
                  ".RESETA(1'b0),.RESETB(reset),.OCE(1'b0),",
                  ".ADA(14'b0),.ADB({1'b0,address,5'b0}),.DI(32'b0),",
                  f".BLKSELA(3'b0),.BLKSELB(3'b0),.DO(data{bank}));"]
    lines += ["assign base0=data0[15:0];", "assign base1=data0[31:16];",
              "assign base2=data1[15:0];", "assign gradient=data1[31:16];"]
    lines += ["`else"]
    for bank, output in enumerate(("base0", "base1", "base2", "gradient")):
        lines += [f"reg [15:0] image{bank}[0:255], output{bank};",
                  f'initial $readmemh("rtl/generated/reciprocal_seed_{bank}.hex",image{bank});',
                  f"always @(posedge clk) if(reset) output{bank}<=0; else if(enable) output{bank}<=image{bank}[address];",
                  f"assign {output}=output{bank};"]
    lines += ["`endif", "endmodule", ""]
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text("\n".join(lines), newline="\n")


if __name__ == "__main__":
    main()
