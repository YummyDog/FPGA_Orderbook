--------------------------------------------------------------------------------
-- File        : ram_sdp.vhd
-- Entity      : ram_sdp
-- Description : Inferred simple dual-port RAM (one write port, one read port,
--               common clock), following the AMD UG901 SDP template.
-- Notes       : - Read latency 1 cycle (2 with G_OUT_REG); must match
--                 C_READ_LATENCY in ram_pkg.
--               - Read-during-write returns old data (READ_FIRST).
--               - G_RAM_STYLE is passed to Vivado as a ram_style hint.
--               - Memory is initialised for simulation only.
-- Standard    : VHDL-2008
--------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity ram_sdp is
  generic (
    G_ADDR_W    : positive := 3;
    G_DATA_W    : positive := 17;

    -- Extra output register. Read latency becomes 2.
    G_OUT_REG   : boolean := false;

    -- "auto" | "block" | "distributed" | "ultra" | "registers"
    G_RAM_STYLE : string := "block"
  );
  port (
    clk   : in  std_logic;

    -- Write port
    we    : in  std_logic;
    waddr : in  std_logic_vector(G_ADDR_W-1 downto 0);
    wdata : in  std_logic_vector(G_DATA_W-1 downto 0);

    -- Read port, registered. Valid G_OUT_REG ? 2 : 1 cycles after raddr.
    raddr : in  std_logic_vector(G_ADDR_W-1 downto 0);
    rdata : out std_logic_vector(G_DATA_W-1 downto 0)
  );
end entity ram_sdp;


architecture rtl of ram_sdp is

  constant C_DEPTH : positive := 2**G_ADDR_W;

  type t_ram is array (0 to C_DEPTH-1) of std_logic_vector(G_DATA_W-1 downto 0);

  -- Initialised for simulation only; hardware contents are not guaranteed
  signal ram : t_ram := (others => (others => '0'));

  attribute ram_style : string;
  attribute ram_style of ram : signal is G_RAM_STYLE;

  signal rdata_1 : std_logic_vector(G_DATA_W-1 downto 0) := (others => '0');

begin

  ------------------------------------------------------------------------------
  -- Memory array (no reset, so it infers as block RAM)
  ------------------------------------------------------------------------------
  p_ram : process (clk) is
  begin
    if rising_edge(clk) then

      if we = '1' then
        ram(to_integer(unsigned(waddr))) <= wdata;
      end if;

      -- Read scheduled before the write above takes effect, giving
      -- read-during-write = old data.
      rdata_1 <= ram(to_integer(unsigned(raddr)));

    end if;
  end process p_ram;

  ------------------------------------------------------------------------------
  -- Optional output register (absorbed into the BRAM output register)
  ------------------------------------------------------------------------------
  gen_out_reg : if G_OUT_REG generate
    p_out : process (clk) is
    begin
      if rising_edge(clk) then
        rdata <= rdata_1;
      end if;
    end process p_out;
  end generate gen_out_reg;

  gen_no_out_reg : if not G_OUT_REG generate
    rdata <= rdata_1;
  end generate gen_no_out_reg;

end architecture rtl;
