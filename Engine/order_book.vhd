--------------------------------------------------------------------------------
-- File        : order_book.vhd
-- Entity      : order_book
-- Description : The order book engine proper. Consumes the normalised command
--               stream (ADD / EXEC / REPLACE / DELETE against an
--               (order_id, side) key), maintains the cuckoo order table and
--               emits ADD / DELETE level mutations to price_storage.
-- Notes       : Semantics (spec 2.6.2):
--               - ADD     insert a resting order at s_price with s_qty
--               - REPLACE order loses priority: remove the old resting qty and
--                         insert at the new price and qty
--               - EXEC    s_qty is an executed delta; the price is recovered
--                         from the stored order (s_px_valid is low)
--               - DELETE  remove the order outright
--               An order reaching zero qty is removed without a Delete, except
--               when s_undisc is set (hence s_undisc is stored).
--
--               IMPORTANT NOTES / possible improvements
--               - First stage is getting each operation to work by itself;
--                 second stage is to get operations working simultaneously
--                 (multi-read RAM module will be needed).
--               - Arbiter for write ports for different processes, OR separate
--                 processes into different modules entirely (an order book top
--                 level will MUX write ports).
--               - For lookup logic a counter could possibly be used instead of
--                 the looking_r signal.
--               - For insertion logic, the write address port is just a delayed
--                 version of the read port (logic could be altered to remove
--                 clutter).
--               - Carry chain explanation in report? (+ zero extra depth with
--                 the < operator)
--               - EXEC into 0 qty / undisclosed handling not implemented.
--               - Master tvalid could possibly be changed to an event signal.
--               - Major cleanup needed.
--               - For master data output to price level storage only ADD and
--                 DELETE ops will be used: EXEC -> DELETE executed amount,
--                 REPLACE -> ADD new order + DELETE old order.
--               - Throughput needs to be tested, i.e. find the earliest point
--                 data can be accepted for both insertion and modify (the
--                 replace op will differentiate them).
--               - PIPELINING: the modify path is pipelined to meet timing on
--                 the board. Applies to all modify ops, however delete/replace
--                 could possibly be reverted.
-- Standard    : VHDL-2008
--------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;
use work.ram_pkg.all;
use work.hash65_pkg.all;
use work.order_book_pkg.all;
entity order_book is
  generic (
    -- Live-order capacity (a single ASX instrument rests far fewer)
    G_MAX_ORDERS : natural := 16384
  );
  port (
    clk    : in std_logic;
    resetn : in std_logic;

    ----------------------------------------------------------------------------
    -- Slave: normalised command bus from book_input_stage
    ----------------------------------------------------------------------------
    s_tvalid : in std_logic;
    s_tready : out std_logic;

    s_op       : in t_book_op; -- ADD / EXEC / REPLACE / DELETE
    s_order_id : in std_logic_vector(63 downto 0);
    s_book_id  : in std_logic_vector(31 downto 0); -- unused while single-instrument
    s_side     : in std_logic; -- 0 = buy, 1 = sell
    s_qty      : in std_logic_vector(31 downto 0); -- absolute on ADD/REPLACE, delta on EXEC
    s_price    : in std_logic_vector(31 downto 0); -- qualified by s_px_valid
    s_px_valid : in std_logic; -- low on EXEC and DELETE
    s_undisc   : in std_logic; -- order rests with zero visible qty
    s_implied  : in std_logic; -- TMC-generated

    busy : out std_logic;

    ----------------------------------------------------------------------------
    -- Order table write port
    ----------------------------------------------------------------------------
    we    : out std_logic;
    wsel  : out t_sel := (others => '0'); -- which table
    waddr : out t_addr; -- slot within that table
    wdata : out t_slot; -- valid + key + value, full width

    ----------------------------------------------------------------------------
    -- Order table read ports
    ----------------------------------------------------------------------------
    raddr : out t_addr_set; -- one address per table
    rdata : in t_slot_set; -- all tables, valid 1 cycle after raddr

    ----------------------------------------------------------------------------
    -- Master: level mutations to price_storage
    ----------------------------------------------------------------------------
    m_tvalid : out std_logic := '0';
    m_tready : in std_logic;

    m_side  : out std_logic                     := '0'; -- 0 = buy, 1 = sell
    m_qty   : out std_logic_vector(31 downto 0) := (others => '0'); -- absolute on ADD/REPLACE, delta on EXEC
    m_price : out std_logic_vector(31 downto 0) := (others => '0'); -- qualified by s_px_valid
    m_op    : out t_book_op                     := OP_ADD; -- ADD / EXEC / REPLACE / DELETE

    ----------------------------------------------------------------------------
    -- Timestamping
    ----------------------------------------------------------------------------
    ts_op   : out t_book_op := OP_ADD; -- for timestamping (sends the original op)
    ts_en   : out std_logic; -- timestamp enable (first we)
    ts_side : out std_logic := '0';
    ts_id   : out std_logic_vector(63 downto 0) := (others => '0')

  );
end entity order_book;
architecture rtl of order_book is
  ------------------------------------------------------------------------------
  -- Handshake
  ------------------------------------------------------------------------------
  signal s_tready_i : std_logic := '0';
  signal s_xfer     : std_logic := '0'; -- slave  handshake completes this cycle
  signal m_xfer     : std_logic := '0'; -- master handshake completes this cycle

  ------------------------------------------------------------------------------
  -- Insertion
  ------------------------------------------------------------------------------
  signal busy_i          : std_logic                                                      := '0';
  signal table_cnt       : unsigned(integer(ceil(log2(real(C_NUM_TABLES)))) - 1 downto 0) := (others => '0'); -- Unsigned counter for number of tables
  signal key_r           : t_vkey                                                         := (others => '0'); -- key reg
  signal addr_r          : t_addr                                                         := (others => '0'); -- addr reg
  signal insertion_we    : std_logic                                                      := '0';
  signal insertion_waddr : t_addr                                                         := (others => '0');
  signal insertion_wdata : t_slot                                                         := (others => '0');
  signal insertion_wsel  : t_sel                                                          := (others => '0');
  signal key             : t_key                                                          := (others => '0');
  signal value           : t_val                                                          := (others => '0');
  signal value_r         : t_val                                                          := (others => '0');
  signal evicting_r      : std_logic                                                      := '0';
  ------------------------------------------------------------------------------
  -- Lookup/Modify/Delete
  ------------------------------------------------------------------------------
  signal lookup_r     : t_key     := (others => '0'); -- hold lookup/delete value
  signal modify_r     : t_val     := (others => '0'); -- hold modification value
  signal lookup_found : std_logic := '0'; -- pipeline bit
  signal looking_r    : std_logic := '0';
  signal modify_we    : std_logic := '0';
  signal modify_waddr : t_addr    := (others => '0');
  signal modify_wdata : t_slot    := (others => '0');
  signal modify_wsel  : t_sel     := (others => '0');
  signal op_r         : t_book_op := OP_ADD;
  signal lookup_store : t_val     := (others => '0');
  signal side_store   : std_logic := '0';
  signal replacing_r  : std_logic := '0'; -- replace order -> ADD and DELETE beats required

  signal raddr_i : t_addr_set := (others => (others => '0'));

  signal wdata_i : t_slot    := (others => '0');
  signal we_i    : std_logic := '0';

begin

  key <= s_order_id & s_side;

  value <= s_qty & s_price & s_undisc & s_implied;

  s_tready <= s_tready_i;
  s_xfer   <= s_tvalid and s_tready_i;

  ------------------------------------------------------------------------------
  -- TABLE COUNTER
  ------------------------------------------------------------------------------
  counter : process (clk)
    -- Cycles through tables individually for insertion.
  begin
    if rising_edge(clk) then
      if resetn = '0' then
        table_cnt <= (others => '0');
        ts_op     <= OP_ADD;
      else
        if s_xfer = '1' then
          table_cnt <= to_unsigned(1, table_cnt'length);
        elsif busy_i = '1' then
          if table_cnt = C_NUM_TABLES - 1 then
            table_cnt <= (others => '0');
          else
            table_cnt <= table_cnt + 1; -- Go to next table
          end if;
        else
          table_cnt <= (others => '0');
        end if;

        if s_xfer = '1' then -- pass op through to ts
          ts_op   <= s_op;
          ts_id   <= s_order_id;
          ts_side <= s_side;
        end if;
      end if;
    end if;
  end process counter;

  ------------------------------------------------------------------------------
  -- INSERTION
  ------------------------------------------------------------------------------
  insert : process (clk) is
  begin
    if rising_edge(clk) then
      if resetn = '0' then
        busy_i          <= '0';
        key_r           <= (others => '0');
        addr_r          <= (others => '0');
        value_r         <= (others => '0');
        insertion_waddr <= (others => '0');
        insertion_wdata <= (others => '0');
        insertion_wsel  <= (others => '0');
        insertion_we    <= '0';
        evicting_r      <= '0';
      else
        -- Both the key and addr registers are taken from the read port every
        -- cycle, except on the first cycle where the key and addr registers are
        -- loaded straight from the input key.
        if s_xfer = '1' and s_op = OP_ADD then
          -- First beat -> AXI handshake complete: key saved to reg + status bit set high
          busy_i  <= '1';
          key_r   <= '1' & key; -- add valid bit
          value_r <= value;
          addr_r  <= hash(key, 0);
        elsif busy_i = '0' then
          key_r   <= (others => '0');
          addr_r  <= (others => '0');
          value_r <= (others => '0');
        else
          key_r   <= rdata(to_integer(table_cnt - 1))(VKEY_RANGE);
          value_r <= rdata(to_integer(table_cnt - 1))(VAL_RANGE);
          addr_r  <= hash(rdata(to_integer(table_cnt - 1))(KEY_RANGE), to_integer(table_cnt));
        end if;

        if busy_i = '1' then
          -- Second beat+ set write ports to write from first table -> eviction logic
          if insertion_we = '1' then
            evicting_r <= '1';
          end if;
          -- Logic to trigger data trf to price level storage on first write cycle

          insertion_we    <= '1';
          insertion_waddr <= addr_r;
          insertion_wdata <= key_r & value_r; -- write key to table
          insertion_wsel  <= std_logic_vector(table_cnt - 1);
          if rdata(to_integer(table_cnt - 1))(C_VALID_BIT) = '0' then
            -- EMPTY slot
            busy_i <= '0';
          end if;
        else
          evicting_r      <= '0';
          insertion_we    <= '0';
          insertion_waddr <= (others => '0');
          insertion_wdata <= (others => '0');
          insertion_wsel  <= (others => '0');

        end if;
      end if;
    end if;
  end process insert;

  ------------------------------------------------------------------------------
  -- LOOKUP, DELETE, MODIFY
  ------------------------------------------------------------------------------
  lookup : process (clk) is
  begin
    if rising_edge(clk) then
      if resetn = '0' then
        lookup_r     <= (others => '0');
        modify_r     <= (others => '0');
        looking_r    <= '0';
        lookup_store <= (others => '0');
        side_store   <= '0';
        modify_waddr <= (others => '0');
        modify_wdata <= (others => '0');
        modify_wsel  <= (others => '0');
        modify_we    <= '0';
        op_r         <= OP_ADD;
        replacing_r  <= '0';
      else
        if s_xfer = '1' and (s_op = OP_DELETE or s_op = OP_REPLACE or s_op = OP_EXEC) then

          looking_r <= '1';
          lookup_r  <= key;
          modify_r  <= value;
          op_r      <= s_op;
        elsif looking_r = '0' and lookup_found = '0' then
          lookup_r <= (others => '0');
          modify_r <= (others => '0');
          op_r     <= OP_ADD;
        end if;

        -- Pipelining is necessary for timing (lookup, then modify).
        if looking_r = '1' then
          for i in 0 to C_NUM_TABLES - 1 loop
            if rdata(i)(KEY_RANGE) = lookup_r and rdata(i)(C_VALID_BIT) = '1' then
              lookup_found <= '1';
              modify_waddr <= raddr_i(i);

              modify_wsel  <= std_logic_vector(to_unsigned(i, modify_wsel'length));
              lookup_store <= rdata(i)(VAL_RANGE);
              side_store   <= rdata(i)(C_VAL_W);

            end if;
          end loop;
          looking_r <= '0';
        elsif lookup_found = '1' then
          -- MODIFY ORDER -> placed in order of priority for logic levels
          --   EXEC    : subtracts the executed qty from the current order only
          --   REPLACE : replaces the whole order
          --   DELETE  : simply clears everything
          modify_we    <= '1';
          modify_wdata <= modify_func(
            op_r,
            lookup_r,
            unsigned(lookup_store),
            modify_r
            );
          lookup_found <= '0';
        else
          modify_we    <= '0';
          modify_waddr <= (others => '0');
          modify_wdata <= (others => '0');
          modify_wsel  <= (others => '0');
        end if;

        -- Logic to assert ADD and DELETE ops for REPLACE
        if op_r = OP_REPLACE and modify_we = '1' then
          replacing_r <= '1';
        else
          replacing_r <= '0';
        end if;

      end if;
    end if;
  end process lookup;

  ------------------------------------------------------------------------------
  -- Handshake / status
  ------------------------------------------------------------------------------
  busy       <= busy_i;
  s_tready_i <= not (busy_i or looking_r or lookup_found);

  ------------------------------------------------------------------------------
  -- READ ADDRESSES
  -- All table reads are set to the address of the input key anticipating a
  -- lookup (exc table 0). Unique piece of code -> functions as both a hash for
  -- lookups for all tables and a hash for initial insertions at table 0.
  -- For insertion logic -> read address for the current table is set to the
  -- address of the key in the previous table.
  ------------------------------------------------------------------------------
  g_raddr_i : for i in 0 to C_NUM_TABLES - 1 generate
    raddr_i(i) <= hash(key, i) when busy_i = '0' else
    hash(rdata(to_integer(table_cnt - 1))(KEY_RANGE), i);
  end generate g_raddr_i;


  g_raddr : for i in 0 to C_NUM_TABLES - 1 generate
    raddr(i) <= raddr_i(i);
  end generate g_raddr;

  ------------------------------------------------------------------------------
  -- MUX for write ports
  ------------------------------------------------------------------------------
  we_i    <= (insertion_we or modify_we);
  we      <= we_i;
  waddr   <= (insertion_waddr or modify_waddr);
  wdata_i <= (insertion_wdata or modify_wdata);
  wdata   <= wdata_i;
  wsel    <= (insertion_wsel or modify_wsel);

  ------------------------------------------------------------------------------
  -- MASTER OUTPUTS (to price level storage)
  -- Asserted based on the operation being performed. Master outputs will be
  -- ADD or DELETE op only -> this allows the price level storage module to
  -- operate without storing order id, using side and qty only to write data.
  -- As insertion and modify logic cannot operate simultaneously (FOR NOW), OR
  -- gates are used to select either.
  --
  -- INSERTION : master output is just the data write to memory. evicting_r
  --             de-asserts tvalid after the initial write, as any eviction
  --             writes are already in the storage module.
  -- DELETION  : once the lookup has found the order to delete, its contents
  --             are written to lookup_store, which is passed to the master
  --             output.
  -- EXECUTE   : the execution packet ONLY contains the qty and price executed
  --             (or deleted), so the master output is the incoming execution
  --             message with a DELETE op.
  -- REPLACE   : the original order is deleted and the new order added. An ADD
  --             op is paired with the incoming message for the first master
  --             output; the next is a DELETION (see above). Controlled by
  --             replacing_r.
  ------------------------------------------------------------------------------
  m_side <= side_store when op_r = OP_DELETE or replacing_r = '1' else
    insertion_wdata(C_VAL_W) or lookup_r(0);

  m_price <= lookup_store(PRICE_RANGE) when op_r = OP_DELETE or replacing_r = '1' or op_r = OP_EXEC else -- EXEC ("E") doesn't contain a price
    insertion_wdata(PRICE_RANGE) or modify_r(PRICE_RANGE);

  m_qty <= lookup_store(QTY_RANGE) when op_r = OP_DELETE or replacing_r = '1' else
    insertion_wdata(QTY_RANGE) or modify_r(QTY_RANGE);

  m_op <= OP_ADD when insertion_we = '1' or (op_r = OP_REPLACE and replacing_r = '0') else
    OP_DELETE;

  m_tvalid <= modify_we or replacing_r or (insertion_we and (not evicting_r));

  ts_en <= (we_i and (not evicting_r)); -- ts enable on first write only

end architecture rtl;
