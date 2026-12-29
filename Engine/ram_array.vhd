--------------------------------------------------------------------------------
-- File        : ram_array.vhd
-- Entity      : ram_array
-- Description : The C_NUM_TABLES hash tables (ram_sdp each), read in parallel
--               with one address per table and written one table at a time
--               (wsel). Geometry comes entirely from ram_pkg.
-- Notes       : - Read latency 1 cycle on every table together.
--               - Read-during-write returns old data; back-to-back writes to
--                 one slot must be held off by the engine (busy).
--               - Elaboration-time assertions reject unbuildable geometries.
-- Standard    : VHDL-2008
--------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.ram_pkg.all;

entity ram_array is
  port (
    clk   : in  std_logic;

    ----------------------------------------------------------------------------
    -- Write port: one table at a time, chosen by wsel
    ----------------------------------------------------------------------------
    we    : in  std_logic;
    wsel  : in  t_sel;
    waddr : in  t_addr;
    wdata : in  t_slot;

    ----------------------------------------------------------------------------
    -- Read ports: every table, every cycle, each with its own address
    ----------------------------------------------------------------------------
    raddr : in  t_addr_set;
    rdata : out t_slot_set
  );
end entity ram_array;


architecture rtl of ram_array is

  -- One write enable per table, at most one high at a time.
  signal we_table : t_table_flags;

begin

  ------------------------------------------------------------------------------
  -- Configuration guard rails (elaboration time)
  ------------------------------------------------------------------------------
  assert C_ADDR_W <= C_ADDR_W_MAX
    report "ram_array: C_ADDR_W = " & integer'image(C_ADDR_W) &
           " declares " & integer'image(C_DEPTH) &
           " slots per table. Above " & integer'image(C_ADDR_W_MAX) &
           " the array will not elaborate in reasonable time or synthesise."
    severity failure;

  assert C_NUM_TABLES <= 16
    report "ram_array: C_NUM_TABLES = " & integer'image(C_NUM_TABLES) &
           ". Each column needs its own physical memory - area is linear and " &
           "load-factor gains are negligible above 4 columns."
    severity warning;

  -- Printed once at elaboration so a simulation log records what was built.
  assert false
    report "ram_array geometry: " & geometry_string
    severity note;

  ------------------------------------------------------------------------------
  -- Decode wsel into per-table write enables (out-of-range wsel is dropped)
  ------------------------------------------------------------------------------
  g_wdecode : for i in 0 to C_NUM_TABLES-1 generate
    we_table(i) <= we when unsigned(wsel) = i else '0';
  end generate g_wdecode;

  ------------------------------------------------------------------------------
  -- The tables: identical and independent, all read every cycle
  ------------------------------------------------------------------------------
  g_tables : for i in 0 to C_NUM_TABLES-1 generate

    u_ram : entity work.ram_sdp
      generic map (
        G_ADDR_W  => C_ADDR_W,
        G_DATA_W  => C_SLOT_W,
        G_OUT_REG => C_RAM_OUT_REG,
        G_RAM_STYLE => "auto"
      )
      port map (
        clk   => clk,
        we    => we_table(i),
        waddr => waddr,
        wdata => wdata,
        raddr => raddr(i),
        rdata => rdata(i)
      );

  end generate g_tables;

end architecture rtl;
