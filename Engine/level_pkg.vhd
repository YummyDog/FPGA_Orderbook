--------------------------------------------------------------------------------
-- File        : level_pkg.vhd
-- Package     : level_cfg_pkg, level_band_pkg, level_pkg
-- Description : Geometry, slot layout and price <-> index map for the direct-
--               mapped price level tables (the level-table counterpart of
--               ram_pkg). Every legal ASX price below the cap owns a fixed slot;
--               there is no window or rebase.
-- Notes       : - Three packages in one file so the band table can be built by a
--                 function before level_pkg sizes its subtypes. Use all three:
--                   use work.level_cfg_pkg.all;  use work.level_band_pkg.all;
--                   use work.level_pkg.all;
--               - ASX tick bands, laid end to end in index space:
--                   band 0  $0.000 - $0.10    0.1c     100 levels  base   0
--                   band 1  $0.100 - $2.00    0.5c     380 levels  base 100
--                   band 2  $2.000 - $100.00  1.0c   9,800 levels  base 480
--                 Index is strictly monotone and bijective over legal prices.
--               - The cap (C_LVL_MAX_CENT) is a synthesis-time bound.
-- Standard    : VHDL-2008
--------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

package level_cfg_pkg is

  ------------------------------------------------------------------------------
  -- CONFIGURATION - price units, cap, and the bands
  ------------------------------------------------------------------------------

  -- Price units per cent on the wire (10 = 1/1000 dollar; 100 = 1/10000).
  -- CONFIRM AGAINST THE ITCH PRICE FIELD DEFINITION - a wrong value silently
  -- maps every price to the wrong level.
  constant C_PX_PER_CENT : positive := 10;

  -- Highest supported price, in cents, exclusive ($100.00). Sets the depth:
  --   $20 -> 2,280 levels   $100 -> 10,280 levels   $500 -> 50,280 levels
  -- Prices at or above the cap are not representable.
  constant C_LVL_MAX_CENT : positive := 10000;

  ------------------------------------------------------------------------------
  -- The band table. Ascending lo_cent (inclusive); each band runs to the next,
  -- the last to C_LVL_MAX_CENT. Ticks in tenths of a cent. Band widths must
  -- divide evenly by their tick (asserted in level_array).
  ------------------------------------------------------------------------------
  type t_band is record
    lo_cent : natural;   -- inclusive lower bound, cents
    tick_tc : positive;  -- tick, tenths of a cent
  end record;

  constant C_NUM_BANDS : positive := 3;

  type t_band_table is array (0 to C_NUM_BANDS - 1) of t_band;

  constant C_BANDS : t_band_table := (
    (lo_cent =>   0, tick_tc =>  1),   -- up to 10c        0.1c
    (lo_cent =>  10, tick_tc =>  5),   -- 10c to $2.00     0.5c
    (lo_cent => 200, tick_tc => 10)    -- $2.00 and above  1c
  );

  ------------------------------------------------------------------------------
  -- Derived band map (computed at elaboration)
  ------------------------------------------------------------------------------
  type t_band_map is record
    lo_px   : natural;   -- inclusive, price units
    hi_px   : natural;   -- exclusive, price units
    tick_px : positive;  -- price units per level
    n_lvl   : natural;   -- levels in this band
    base    : natural;   -- index of this band's first level
  end record;

  type t_band_map_table is array (0 to C_NUM_BANDS - 1) of t_band_map;

  function build_band_map return t_band_map_table;

end package level_cfg_pkg;


package body level_cfg_pkg is

  function build_band_map return t_band_map_table is
    variable r    : t_band_map_table;
    variable base : natural := 0;
    variable lo   : natural;
    variable hi   : natural;
    variable tick : positive;
  begin
    for b in 0 to C_NUM_BANDS - 1 loop

      lo := C_BANDS(b).lo_cent * C_PX_PER_CENT;

      if b = C_NUM_BANDS - 1 then
        hi := C_LVL_MAX_CENT * C_PX_PER_CENT;
      else
        hi := C_BANDS(b + 1).lo_cent * C_PX_PER_CENT;
      end if;

      -- tick_tc is tenths of a cent, so scale by C_PX_PER_CENT / 10.
      tick := (C_BANDS(b).tick_tc * C_PX_PER_CENT) / 10;

      r(b) := (lo_px   => lo,
               hi_px   => hi,
               tick_px => tick,
               n_lvl   => (hi - lo) / tick,
               base    => base);

      base := base + (hi - lo) / tick;

    end loop;

    return r;
  end function;

end package body level_cfg_pkg;


--------------------------------------------------------------------------------
-- Package     : level_band_pkg
-- Description : The derived band map, built from level_cfg_pkg after its body
--               has elaborated.
--------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.level_cfg_pkg.all;

package level_band_pkg is

  constant C_BAND_MAP : t_band_map_table := build_band_map;

  -- Total legal prices (levels actually used)
  constant C_LVL_LEVELS : positive :=
    C_BAND_MAP(C_NUM_BANDS - 1).base + C_BAND_MAP(C_NUM_BANDS - 1).n_lvl;

  -- Highest representable price, exclusive
  constant C_LVL_MAX_PX : positive := C_LVL_MAX_CENT * C_PX_PER_CENT;

end package level_band_pkg;


--------------------------------------------------------------------------------
-- Package     : level_pkg
-- Description : Level table geometry, slot layout, types and the
--               price <-> index map.
-- Notes       : - Slot (MSB..LSB): side | qty | price. Price is stored to keep
--                 index_price() off the publish path; side is a redundant
--                 consistency check (C_LVL_SIDE_W = 0 drops it).
--               - No valid bit: occupancy is a per-side flip-flop bitmap in
--                 price_storage, so the RAM never needs an init walk. A level
--                 read while its occupancy bit is clear is garbage.
--------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

use work.level_cfg_pkg.all;
use work.level_band_pkg.all;

package level_pkg is

  ------------------------------------------------------------------------------
  -- CONFIGURATION - the remaining sweep knobs
  ------------------------------------------------------------------------------

  -- Levels per group in the two-stage top-of-book priority encoder, as address
  -- bits (best near C_LVL_ADDR_W / 2). Also the used-depth rounding unit.
  constant C_LVL_GRP_W : positive := 5;

  -- Independent level tables, one per side (own physical memory each)
  constant C_NUM_SIDES : positive := 2;

  -- Slot fields. Setting C_LVL_SIDE_W to 0 drops the redundant side bit.
  constant C_LVL_SIDE_W  : natural  := 1;
  constant C_LVL_QTY_W   : positive := 32;
  constant C_LVL_PRICE_W : positive := 32;

  -- "auto" | "block" | "distributed" | "ultra" | "registers"
  constant C_LVL_RAM_STYLE : string := "auto";

  -- Extra output register on the level RAMs (read latency 2). A design
  -- change: the aggregation forwarding logic assumes the latency.
  constant C_LVL_RAM_OUT_REG : boolean := false;

  ------------------------------------------------------------------------------
  -- Derived geometry
  ------------------------------------------------------------------------------
  constant C_LVL_GRP : positive := 2 ** C_LVL_GRP_W;

  -- Used depth, rounded up to a whole number of encoder groups (not a power
  -- of two)
  constant C_LVL_USED : positive :=
    ((C_LVL_LEVELS + C_LVL_GRP - 1) / C_LVL_GRP) * C_LVL_GRP;

  constant C_LVL_NUM_GRP : positive := C_LVL_USED / C_LVL_GRP;

  -- Address width and allocated depth (slots C_LVL_USED..C_LVL_DEPTH-1 are
  -- never written)
  constant C_LVL_ADDR_W : positive := natural(ceil(log2(real(C_LVL_USED))));

  constant C_LVL_DEPTH : positive := 2 ** C_LVL_ADDR_W;

  constant C_LEVEL_W : positive := C_LVL_SIDE_W + C_LVL_QTY_W + C_LVL_PRICE_W;

  -- Bits needed to name one side (maximum() avoids a null vector)
  constant C_LVL_SEL_W : positive :=
    maximum(1, natural(ceil(log2(real(C_NUM_SIDES)))));

  -- One memory per side.
  constant C_LVL_TOTAL_BITS : natural := C_LVL_DEPTH * C_LEVEL_W * C_NUM_SIDES;

  constant C_LVL_READ_LATENCY : positive := 1 + boolean'pos(C_LVL_RAM_OUT_REG);

  ------------------------------------------------------------------------------
  -- Guard rails
  ------------------------------------------------------------------------------
  constant C_LVL_ADDR_W_MAX : positive := 18;

  ------------------------------------------------------------------------------
  -- Slot layout
  --
  --    MSB                                      LSB
  --   +------+---------------+------------------+
  --   | side |      qty      |      price       |
  --   +------+---------------+------------------+
  ------------------------------------------------------------------------------
  constant C_LVL_SIDE_BIT : natural := C_LEVEL_W - 1;

  constant C_LVL_QTY_HI : natural := C_LEVEL_W - 1 - C_LVL_SIDE_W;
  constant C_LVL_QTY_LO : natural := C_LVL_PRICE_W;

  constant C_LVL_PRICE_HI : natural := C_LVL_PRICE_W - 1;
  constant C_LVL_PRICE_LO : natural := 0;

  constant C_LVL_HAS_SIDE : boolean := C_LVL_SIDE_W > 0;

  ------------------------------------------------------------------------------
  -- Range subtypes
  ------------------------------------------------------------------------------
  subtype LVL_QTY_RANGE   is integer range C_LVL_QTY_HI downto C_LVL_QTY_LO;
  subtype LVL_PRICE_RANGE is integer range C_LVL_PRICE_HI downto C_LVL_PRICE_LO;
  subtype LVL_ALL_RANGE   is integer range C_LEVEL_W - 1 downto 0;

  -- qty and price, dropping the side bit (side implied by wsel)
  subtype LVL_PAYLOAD_RANGE is integer range C_LVL_QTY_HI downto 0;

  ------------------------------------------------------------------------------
  -- Types
  ------------------------------------------------------------------------------
  subtype t_lvl_addr  is std_logic_vector(C_LVL_ADDR_W - 1 downto 0);
  subtype t_lvl_sel   is std_logic_vector(C_LVL_SEL_W - 1 downto 0);
  subtype t_level     is std_logic_vector(C_LEVEL_W - 1 downto 0);
  subtype t_lvl_qty   is std_logic_vector(C_LVL_QTY_W - 1 downto 0);
  subtype t_lvl_qty_u is unsigned(C_LVL_QTY_W - 1 downto 0);
  subtype t_lvl_price is std_logic_vector(C_LVL_PRICE_W - 1 downto 0);

  -- Occupancy: one flip-flop per used level, held in price_storage
  subtype t_lvl_occ is std_logic_vector(C_LVL_USED - 1 downto 0);

  type t_lvl_occ_set is array (0 to C_NUM_SIDES - 1) of t_lvl_occ;

  -- One read address and one read result per side
  type t_lvl_addr_set is array (0 to C_NUM_SIDES - 1) of t_lvl_addr;
  type t_level_set    is array (0 to C_NUM_SIDES - 1) of t_level;

  -- One bit per side, for per-table flags.
  subtype t_lvl_flags is std_logic_vector(0 to C_NUM_SIDES - 1);

  constant C_LEVEL_EMPTY : t_level := (others => '0');

  ------------------------------------------------------------------------------
  -- Price <-> index map. px_index is combinational (band compares + constant
  -- division); register it before the RAM address path.
  -- Every price is assumed legal: out-of-range maps to level 0, off-tick
  -- prices truncate to their tick's level.
  ------------------------------------------------------------------------------
  function px_index (price : std_logic_vector) return t_lvl_addr;
  function index_price (idx : t_lvl_addr) return t_lvl_price;

  ------------------------------------------------------------------------------
  -- Slot accessors (use instead of open-coded bit ranges)
  ------------------------------------------------------------------------------
  function make_level (side : std_logic;
                       qty  : t_lvl_qty;
                       px   : t_lvl_price) return t_level;

  function level_side  (l : t_level) return std_logic;
  function level_qty   (l : t_level) return t_lvl_qty;
  function level_qty_u (l : t_level) return t_lvl_qty_u;
  function level_price (l : t_level) return t_lvl_price;

  -- True when the slot's stored side matches the table it was read from
  function level_side_ok (l : t_level; side : std_logic) return boolean;

  -- Human-readable geometry, for a simulation report line
  function band_map_string return string;
  function level_geometry_string return string;

end package level_pkg;


package body level_pkg is

  ------------------------------------------------------------------------------
  -- Price -> level index. Unsigned throughout (a 32-bit price would
  -- overflow integer).
  ------------------------------------------------------------------------------
  function px_index (price : std_logic_vector) return t_lvl_addr is
    variable p : unsigned(price'length - 1 downto 0);
    variable i : unsigned(C_LVL_ADDR_W - 1 downto 0) := (others => '0');
  begin
    p := unsigned(price);

    for b in 0 to C_NUM_BANDS - 1 loop
      if p >= C_BAND_MAP(b).lo_px and p < C_BAND_MAP(b).hi_px then
        i := resize(
               (p - C_BAND_MAP(b).lo_px) / C_BAND_MAP(b).tick_px
                 + C_BAND_MAP(b).base,
               C_LVL_ADDR_W);
      end if;
    end loop;

    return std_logic_vector(i);
  end function;

  ------------------------------------------------------------------------------
  -- Level index -> price
  ------------------------------------------------------------------------------
  function index_price (idx : t_lvl_addr) return t_lvl_price is
    variable i : unsigned(C_LVL_ADDR_W - 1 downto 0);
    variable p : unsigned(C_LVL_PRICE_W - 1 downto 0) := (others => '0');
  begin
    i := unsigned(idx);

    for b in 0 to C_NUM_BANDS - 1 loop
      if i >= C_BAND_MAP(b).base
         and i < C_BAND_MAP(b).base + C_BAND_MAP(b).n_lvl then
        p := resize(
               (i - C_BAND_MAP(b).base) * C_BAND_MAP(b).tick_px
                 + C_BAND_MAP(b).lo_px,
               C_LVL_PRICE_W);
      end if;
    end loop;

    return std_logic_vector(p);
  end function;

  ------------------------------------------------------------------------------
  -- Build a slot from its fields
  ------------------------------------------------------------------------------
  function make_level (side : std_logic;
                       qty  : t_lvl_qty;
                       px   : t_lvl_price) return t_level is
    variable v_side : std_logic_vector(C_LVL_SIDE_W - 1 downto 0);
  begin
    if C_LVL_HAS_SIDE then
      v_side := (others => side);
      return v_side & qty & px;
    else
      return qty & px;
    end if;
  end function;

  function level_side (l : t_level) return std_logic is
  begin
    if C_LVL_HAS_SIDE then
      return l(C_LVL_SIDE_BIT);
    else
      return '0';
    end if;
  end function;

  function level_qty (l : t_level) return t_lvl_qty is
  begin
    return l(C_LVL_QTY_HI downto C_LVL_QTY_LO);
  end function;

  function level_qty_u (l : t_level) return t_lvl_qty_u is
  begin
    return unsigned(l(C_LVL_QTY_HI downto C_LVL_QTY_LO));
  end function;

  function level_price (l : t_level) return t_lvl_price is
  begin
    return l(C_LVL_PRICE_HI downto C_LVL_PRICE_LO);
  end function;

  function level_side_ok (l : t_level; side : std_logic) return boolean is
  begin
    if not C_LVL_HAS_SIDE then
      return true;
    end if;
    return l(C_LVL_SIDE_BIT) = side;
  end function;

  ------------------------------------------------------------------------------
  -- Band map report string
  ------------------------------------------------------------------------------
  function band_map_string return string is
  begin
    return integer'image(C_BAND_MAP(0).n_lvl) & " + " &
           integer'image(C_BAND_MAP(1).n_lvl) & " + " &
           integer'image(C_BAND_MAP(2).n_lvl) & " levels @ ticks " &
           integer'image(C_BAND_MAP(0).tick_px) & "/" &
           integer'image(C_BAND_MAP(1).tick_px) & "/" &
           integer'image(C_BAND_MAP(2).tick_px) & " px";
  end function;

  function level_geometry_string return string is
  begin
    return integer'image(C_NUM_SIDES) & " sides x " &
           integer'image(C_LVL_LEVELS) & " legal prices (" &
           band_map_string & "), max $" &
           integer'image(C_LVL_MAX_CENT / 100) & ", used depth " &
           integer'image(C_LVL_USED) & ", allocated " &
           integer'image(C_LVL_DEPTH) & " (" &
           integer'image(C_LVL_ADDR_W) & " addr bits), slot " &
           integer'image(C_LEVEL_W) & "b (side " &
           integer'image(C_LVL_SIDE_W) & "b, qty " &
           integer'image(C_LVL_QTY_W) & "b, price " &
           integer'image(C_LVL_PRICE_W) & "b), " &
           integer'image(C_NUM_SIDES) & " memories, " &
           integer'image(C_LVL_TOTAL_BITS) & " bits, read latency " &
           integer'image(C_LVL_READ_LATENCY);
  end function;

end package body level_pkg;
