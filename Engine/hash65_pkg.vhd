--------------------------------------------------------------------------------
-- File        : hash65_pkg.vhd
-- Package     : hash65_pkg
-- Description : C_NUM_TABLES independent hash functions mapping the 65-bit key
--               (side & order_id) to a C_ADDR_W-bit table address.
-- Notes       : - Key = side(1) & order_id(64); IDs are unique only per book
--                 and side. Build keys with make_key().
--               - Each address bit is the XOR of key bits selected by a mask
--                 (linear over GF(2)). Mask rows: xorshift upper bits + one-hot
--                 low bits, so every map is full rank and balanced, and the
--                 tables disagree on collisions.
--               - Cost: C_NUM_TABLES * C_ADDR_W XOR trees, ~2 LUT levels,
--                 single cycle.
--               - Requires C_KEY_W = 65 in ram_pkg.
-- Standard    : VHDL-2008
--------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.ram_pkg.all;

package hash65_pkg is

  ------------------------------------------------------------------------------
  -- Key layout
  ------------------------------------------------------------------------------
  constant C_ORDER_ID_W  : positive := 64;
  constant C_SIDE_BIT    : natural  := C_ORDER_ID_W;   -- 64
  constant C_HASH65_KEY_W : positive := C_ORDER_ID_W + 1;  -- 65

  -- Build a key from its parts. side: 0 = buy, 1 = sell.
  function make_key (order_id : std_logic_vector(C_ORDER_ID_W-1 downto 0);
                     side     : std_logic) return t_key;

  function key_order_id (k : t_key) return std_logic_vector;
  function key_side     (k : t_key) return std_logic;

  ------------------------------------------------------------------------------
  -- Use the low key bits directly for table 0 instead of an XOR tree (only
  -- valid if the low order-ID bits are well distributed)
  ------------------------------------------------------------------------------
  constant C_HASH_T0_IDENTITY : boolean := false;

  type t_mask_rows   is array (0 to C_ADDR_W-1) of t_key;
  type t_mask_tables is array (0 to C_NUM_TABLES-1) of t_mask_rows;

  ------------------------------------------------------------------------------
  -- Deferred constant, given its value in the package body (build_masks
  -- cannot be called before the body is elaborated, LRM 14.4.2)
  ------------------------------------------------------------------------------
  constant C_HASH_MASK : t_mask_tables;

  ------------------------------------------------------------------------------
  -- XOR-reduce a vector to a single bit (explicit, not the 2008 unary xor)
  ------------------------------------------------------------------------------
  function xor_reduce (v : std_logic_vector) return std_logic;

  -- Address of key in one table
  function hash (key : t_key; tbl : natural) return t_addr;

  -- Every table's address at once (feeds ram_array raddr)
  function hash_all (key : t_key) return t_addr_set;

end package hash65_pkg;


package body hash65_pkg is

  ------------------------------------------------------------------------------
  -- Build a key from its parts
  ------------------------------------------------------------------------------
  function make_key (order_id : std_logic_vector(C_ORDER_ID_W-1 downto 0);
                     side     : std_logic) return t_key is
  begin
    return side & order_id;
  end function;

  function key_order_id (k : t_key) return std_logic_vector is
  begin
    return k(C_ORDER_ID_W-1 downto 0);
  end function;

  function key_side (k : t_key) return std_logic is
  begin
    return k(C_SIDE_BIT);
  end function;

  ------------------------------------------------------------------------------
  -- Deterministic bit source for the masks (Marsaglia 64-bit xorshift,
  -- elaboration only)
  ------------------------------------------------------------------------------
  function xorshift64 (x : unsigned(63 downto 0)) return unsigned is
    variable v : unsigned(63 downto 0) := x;
  begin
    v := v xor shift_left(v, 13);
    v := v xor shift_right(v, 7);
    v := v xor shift_left(v, 17);
    return v;
  end function;

  ------------------------------------------------------------------------------
  -- Mask generation (local to the body)
  ------------------------------------------------------------------------------
  function build_masks return t_mask_tables is
    variable m : t_mask_tables;
    variable s : unsigned(63 downto 0) := x"9E3779B97F4A7C15";  -- golden ratio
    variable v : t_key;
  begin
    for t in 0 to C_NUM_TABLES-1 loop
      for b in 0 to C_ADDR_W-1 loop

        -- Upper bits: one xorshift draw per bit (side included)
        for i in C_KEY_W-1 downto 0 loop
          s    := xorshift64(s);
          v(i) := s(0);
        end loop;

        -- Low C_ADDR_W bits: one-hot at b (full rank, balanced)
        v(C_ADDR_W-1 downto 0) := (others => '0');
        v(b)                   := '1';

        m(t)(b) := v;
      end loop;
    end loop;
    return m;
  end function;

  ------------------------------------------------------------------------------
  -- Completion of the deferred constant
  ------------------------------------------------------------------------------
  constant C_HASH_MASK : t_mask_tables := build_masks;

  ------------------------------------------------------------------------------
  -- XOR-reduce
  ------------------------------------------------------------------------------
  function xor_reduce (v : std_logic_vector) return std_logic is
    variable acc : std_logic := '0';
  begin
    for i in v'range loop
      acc := acc xor v(i);
    end loop;
    return acc;
  end function;

  ------------------------------------------------------------------------------
  -- h(b) = parity of the key bits selected by mask row b (one XOR tree per
  -- address bit)
  ------------------------------------------------------------------------------
  function hash (key : t_key; tbl : natural) return t_addr is
    variable h : t_addr;
  begin
    assert tbl < C_NUM_TABLES
      report "hash: table index " & integer'image(tbl) & " out of range"
      severity failure;

    if C_HASH_T0_IDENTITY and tbl = 0 then
      return key(C_ADDR_W-1 downto 0);
    end if;

    for b in 0 to C_ADDR_W-1 loop
      h(b) := xor_reduce(key and C_HASH_MASK(tbl)(b));
    end loop;

    return h;
  end function;

  ------------------------------------------------------------------------------
  -- All tables in parallel. On insertion recompute from the key in flight
  -- at every hop (the victim's hash, not the original key's).
  ------------------------------------------------------------------------------
  function hash_all (key : t_key) return t_addr_set is
    variable a : t_addr_set;
  begin
    for t in 0 to C_NUM_TABLES-1 loop
      a(t) := hash(key, t);
    end loop;
    return a;
  end function;

end package body hash65_pkg;
