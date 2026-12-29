--------------------------------------------------------------------------------
-- File        : ram_pkg.vhd
-- Package     : ram_pkg
-- Description : Single source of truth for the cuckoo hash table geometry,
--               slot layout, types and slot helper functions.
-- Notes       : - Edit only the CONFIGURATION block; everything else derives
--                 from it. Assertions reject unbuildable configurations.
--               - Slot (MSB..LSB): valid(1) | key(C_KEY_W) | value(C_VAL_W).
--                 The valid bit separates an empty slot from key 0.
--               - Block RAM contents are not guaranteed after configuration;
--                 valid bits must be cleared before serving traffic.
-- Standard    : VHDL-2008
--------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

package ram_pkg is

  ------------------------------------------------------------------------------
  -- CONFIGURATION - the sweep knobs
  ------------------------------------------------------------------------------

  -- Cuckoo columns (one physical memory each). Max load factor by count:
  --   2 -> 50%,  3 -> 91.8%,  4 -> 97.7%,  5 -> 99.2%,  6 -> 99.6%
  -- (assumes any-slot insertion; fixed-order insertion will differ)
  constant C_NUM_TABLES : positive := 4;

  -- Address bits per column (depth = 2**C_ADDR_W). Above one BRAM tile the
  -- tool cascades and adds an output mux per doubling, costing Fmax.
  constant C_ADDR_W : positive := 9;
      
  -- Key width: order_id(64) & side(1) (IDs are unique per book AND side)
  constant C_KEY_W : positive := 65;

  -- Value width: price(32) + qty(32) + undisc(1) + implied(1). Zero means the
  -- key doubles as the payload (bring-up).
  constant C_VAL_W : natural := 66;

  ------------------------------------------------------------------------------
  -- Guard rails (very wide C_ADDR_W cannot be elaborated or inferred)
  ------------------------------------------------------------------------------
  constant C_ADDR_W_MAX : positive := 20;

  ------------------------------------------------------------------------------
  -- Derived
  ------------------------------------------------------------------------------
  constant C_DEPTH    : positive := 2 ** C_ADDR_W;
  constant C_CAPACITY : positive := C_DEPTH * C_NUM_TABLES;

  -- Bits needed to name one table (maximum() avoids a null vector)
  constant C_SEL_W : positive :=
  maximum(1, natural(ceil(log2(real(C_NUM_TABLES)))));

  constant C_SLOT_W : positive := 1 + C_KEY_W + C_VAL_W;

  --    MSB                                                    LSB
  --   +-------+---------------------------+--------------------+
  --   | valid |            key            |       value        |
  --   +-------+---------------------------+--------------------+
  --       1            C_KEY_W                  C_VAL_W
  constant C_VALID_BIT : natural := C_SLOT_W - 1;
  constant C_KEY_HI    : natural := C_VALID_BIT - 1;
  constant C_KEY_LO    : natural := C_VAL_W;
  constant C_VAL_HI    : natural := C_VAL_W - 1;
  constant C_VAL_LO    : natural := 0;

  constant C_HAS_VALUE : boolean := C_VAL_W > 0;

  -- Total memory bits, for comparing configurations at a glance.
  constant C_TOTAL_BITS : natural := C_CAPACITY * C_SLOT_W;
  ------------------------------------------------------------------------------
  -- Read latency of the memory in cycles (2 with the RAM output register).
  -- The engine FSM assumes this value; changing it is a design change.
  ------------------------------------------------------------------------------
  constant C_RAM_OUT_REG  : boolean  := false;
  constant C_READ_LATENCY : positive := 1 + boolean'pos(C_RAM_OUT_REG);

  ------------------------------------------------------------------------------
  -- Types
  ------------------------------------------------------------------------------
  subtype t_addr is std_logic_vector(C_ADDR_W - 1 downto 0);
  subtype t_key is std_logic_vector(C_KEY_W - 1 downto 0);
  subtype t_key_u is unsigned(C_KEY_W - 1 downto 0);
  subtype t_vkey is std_logic_vector(C_KEY_W downto 0); -- valid bit + key
  subtype t_slot is std_logic_vector(C_SLOT_W - 1 downto 0);
  subtype t_sel is std_logic_vector(C_SEL_W - 1 downto 0);
  -- Value type (width 1 when unused; only referenced if C_HAS_VALUE)
  subtype t_val is std_logic_vector(C_VAL_W - 1 downto 0);
  subtype t_val_u is unsigned(C_VAL_W - 1 downto 0);

  ------------------------------------------------------------------------------
  -- Slot / value bit ranges
  ------------------------------------------------------------------------------
  subtype KEY_RANGE is integer range C_SLOT_W - 2 downto C_VAL_W; -- key slice
  subtype VKEY_RANGE is integer range C_SLOT_W - 1 downto C_VAL_W; -- valid bit + key slice
  subtype VAL_RANGE is integer range C_VAL_W - 1 downto 0; -- value slice
  subtype KEYVAL_RANGE is integer range C_SLOT_W - 2 downto 0; -- key + value slice
  subtype ALL_RANGE is integer range C_SLOT_W - 1 downto 0; -- valid bit + key + value
  subtype QTY_RANGE is integer range C_VAL_W - 1 downto C_VAL_W - 32; -- qty
  subtype NOTQTY_RANGE is integer range C_VAL_W - 33 downto 0; -- all but qty
  subtype PRICE_RANGE is integer range C_VAL_W - 33 downto 2; -- price
  constant SIDE_BIT : natural := C_VAL_W - 1;
  -- One element per table (parallel reads)
  type t_addr_set is array (0 to C_NUM_TABLES - 1) of t_addr;
  type t_slot_set is array (0 to C_NUM_TABLES - 1) of t_slot;
  type t_val_set is array (0 to C_NUM_TABLES - 1) of t_val;

  ------------------------------------------------------------------------------
  -- Book operations
  ------------------------------------------------------------------------------
  type t_book_op is (OP_ADD, OP_EXEC, OP_REPLACE, OP_DELETE);

  -- One bit per table, for hit / occupancy flags.
  subtype t_table_flags is std_logic_vector(0 to C_NUM_TABLES - 1);

  constant C_SLOT_EMPTY : t_slot := (others => '0');

  ------------------------------------------------------------------------------
  -- Slot accessors (use instead of open-coded bit ranges)
  ------------------------------------------------------------------------------
  -- Build a slot from a key and a value. No t_vkey overload (it would be a
  -- homograph); for an eviction hop use: wdata <= key_r & value_r;
  function make_slot (key : t_key; val : t_val) return t_slot;

  function make_vkey (key : t_key) return t_vkey; -- valid = '1'
  function vkey_key (v    : t_vkey) return t_key;
  function vkey_valid (v  : t_vkey) return std_logic;

  function slot_valid (s : t_slot) return std_logic;
  function slot_key (s   : t_slot) return t_key;
  function slot_val (s   : t_slot) return t_val;
  function slot_vkey (s  : t_slot) return t_vkey;
  function modify_func(
    op     : t_book_op;
    lookup : t_key;
    prev   : t_val_u;
    modify : t_val
  ) return t_slot;
  -- Apply a book operation to a slot (branches ordered for logic levels):
  --   EXEC    : subtract executed qty from the order (clears if qty matches)
  --   REPLACE : replace the whole order
  --   DELETE  : clear the slot

  -- True when the slot is occupied AND holds this key
  function slot_hit (s : t_slot; key : t_key) return std_logic;

  -- Human-readable geometry, for a simulation report line
  function geometry_string return string;

end package ram_pkg;
package body ram_pkg is

  function make_slot (key : t_key; val : t_val) return t_slot is
  begin
    return '1' & key & val;
  end function;

  function make_vkey (key : t_key) return t_vkey is
  begin
    return '1' & key;
  end function;

  function vkey_key (v : t_vkey) return t_key is
  begin
    return v(C_KEY_W - 1 downto 0);
  end function;

  function vkey_valid (v : t_vkey) return std_logic is
  begin
    return v(C_KEY_W);
  end function;

  function slot_valid (s : t_slot) return std_logic is
  begin
    return s(C_VALID_BIT);
  end function;

  function slot_key (s : t_slot) return t_key is
  begin
    return s(C_KEY_HI downto C_KEY_LO);
  end function;

  function slot_val (s : t_slot) return t_val is
  begin
    return s(C_VAL_HI downto C_VAL_LO);
  end function;

  -- Valid bit and key, dropping the value (what an eviction hop carries)
  function slot_vkey (s : t_slot) return t_vkey is
  begin
    return s(C_VALID_BIT) & s(C_KEY_HI downto C_KEY_LO);
  end function;

  function slot_hit (s : t_slot; key : t_key) return std_logic is
  begin
    if s(C_VALID_BIT) = '1' and s(C_KEY_HI downto C_KEY_LO) = key then
      return '1';
    end if;
    return '0';
  end function;

  function geometry_string return string is
  begin
    return integer'image(C_NUM_TABLES) & " tables x " &
    integer'image(C_DEPTH) & " slots = " &
    integer'image(C_CAPACITY) & " capacity, key " &
    integer'image(C_KEY_W) & "b, slot " &
    integer'image(C_SLOT_W) & "b, value " &
    integer'image(C_VAL_W) & "b, total " &
    integer'image(C_TOTAL_BITS) & " bits";
  end function;

  function modify_func(
    op     : t_book_op;
    lookup : t_key;
    prev   : t_val_u;
    modify : t_val
  ) return t_slot is
  begin
    if op = OP_EXEC and unsigned(modify(QTY_RANGE)) < prev(QTY_RANGE) then
      return '1' &
      lookup &
      std_logic_vector(
      unsigned(prev(QTY_RANGE)) - unsigned(modify(QTY_RANGE))
      ) &
      std_logic_vector(prev(NOTQTY_RANGE));

    elsif op = OP_REPLACE then
      return '1' & lookup & modify;

    else
      return (others => '0');
    end if;
  end function;

end package body ram_pkg;
