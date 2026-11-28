`timescale 1ns/1ps

module data_cache_tb;

  parameter integer MAX_WAIT_CYCLES = 200000;
  parameter integer MEM_WORDS = 65536;

  reg         i_clk;
  reg         i_rst_n;

  reg  [31:0] i_ahb5_addr;
  reg         i_ahb5_we;
  reg  [1:0]  i_ahb5_trans;
  reg  [2:0]  i_ahb5_size;
  reg  [31:0] i_ahb5_wdata;
  wire [31:0] o_ahb5_rdata;
  wire        o_ahb5_ready;
  wire        o_ahb5_resp;

  wire        o_wb_cyc;
  wire        o_wb_stb;
  wire        o_wb_we;
  wire [1:0]  o_wb_bte;
  wire [2:0]  o_wb_cti;
  wire [3:0]  o_wb_sel;
  wire [31:0] o_wb_addr;
  wire [31:0] o_wb_wdata;
  reg  [31:0] i_wb_rdata;
  reg         wb_ack;
  wire        i_wb_ack;
  wire        i_wb_err;

  reg         i_spr_flush;
  reg  [1:0]  i_spr_cache_size;
  reg  [1:0]  i_spr_associativity;
  reg  [1:0]  i_spr_cache_line_size;
  reg         i_spr_write_policy;

  // Optional bus-error injection hook. The main regression keeps it disabled;
  // enable it in a directed test if error-recovery behavior is being specified.
  reg         inject_wb_error;

  reg [31:0] wb_mem  [0:MEM_WORDS-1];
  reg [31:0] ref_mem [0:MEM_WORDS-1];
  wire [15:0] wb_word_index;

  integer failures;
  integer passes;
  integer total_configs;
  integer total_ahb_reads;
  integer total_ahb_writes;
  integer wb_read_beats;
  integer wb_write_beats;
  integer cycles;
  integer k;

  // Wishbone burst sequence monitor.
  reg        burst_seq_active;
  reg [31:0] burst_expected_addr;
  reg        burst_expected_we;

  // A dirty word is deliberately left in the cache at the end of each
  // configuration. The next configuration change must flush it before the
  // new configuration becomes active.
  reg        reconfig_check_pending;
  reg [31:0] reconfig_check_addr;

  // Wishbone model: deterministic variable ACK latency, one ACK per beat.
  integer wb_wait_count;
  integer wb_delay_seed;

  data_cache dut (
    .i_clk(i_clk),
    .i_rst_n(i_rst_n),

    .i_ahb5_addr(i_ahb5_addr),
    .i_ahb5_we(i_ahb5_we),
    .i_ahb5_trans(i_ahb5_trans),
    .i_ahb5_size(i_ahb5_size),
    .i_ahb5_wdata(i_ahb5_wdata),
    .o_ahb5_rdata(o_ahb5_rdata),
    .o_ahb5_ready(o_ahb5_ready),
    .o_ahb5_resp(o_ahb5_resp),

    .o_wb_cyc(o_wb_cyc),
    .o_wb_stb(o_wb_stb),
    .o_wb_we(o_wb_we),
    .o_wb_bte(o_wb_bte),
    .o_wb_cti(o_wb_cti),
    .o_wb_sel(o_wb_sel),
    .o_wb_addr(o_wb_addr),
    .o_wb_wdata(o_wb_wdata),
    .i_wb_rdata(i_wb_rdata),
    .i_wb_ack(i_wb_ack),
    .i_wb_err(i_wb_err),

    .i_spr_flush(i_spr_flush),
    .i_spr_cache_size(i_spr_cache_size),
    .i_spr_associativity(i_spr_associativity),
    .i_spr_cache_line_size(i_spr_cache_line_size),
    .i_spr_write_policy(i_spr_write_policy)
  );

  assign i_wb_ack = wb_ack;
  assign i_wb_err = inject_wb_error && o_wb_cyc && o_wb_stb;
  assign wb_word_index = o_wb_addr[17:2];

  always #5 i_clk = ~i_clk;

  // Combinational read port for the Wishbone backing memory.
  always @(*) begin
    i_wb_rdata = wb_mem[wb_word_index];
  end

  // Generate a delayed ACK. ACK is asserted on a falling edge and consumed by
  // the DUT and memory model on the following rising edge.
  always @(negedge i_clk or negedge i_rst_n) begin
    if (!i_rst_n) begin
      wb_ack       <= 1'b0;
      wb_wait_count <= 0;
      wb_delay_seed <= 0;
    end else begin
      if (!(o_wb_cyc && o_wb_stb)) begin
        wb_ack        <= 1'b0;
        wb_wait_count <= 0;
      end else if (wb_ack) begin
        wb_ack        <= 1'b0;
        wb_delay_seed <= wb_delay_seed + 1;
        wb_wait_count <= ((o_wb_addr[5:2] ^ o_wb_addr[9:6] ^ wb_delay_seed) & 3);
      end else if (wb_wait_count == 0) begin
        wb_ack <= 1'b1;
      end else begin
        wb_ack        <= 1'b0;
        wb_wait_count <= wb_wait_count - 1;
      end
    end
  end

  // Commit each accepted Wishbone beat to backing memory.
  always @(posedge i_clk) begin
    if (i_rst_n && o_wb_cyc && o_wb_stb && i_wb_ack && !i_wb_err) begin
      if (o_wb_we) begin
        if (o_wb_sel[0]) wb_mem[wb_word_index][7:0]   <= o_wb_wdata[7:0];
        if (o_wb_sel[1]) wb_mem[wb_word_index][15:8]  <= o_wb_wdata[15:8];
        if (o_wb_sel[2]) wb_mem[wb_word_index][23:16] <= o_wb_wdata[23:16];
        if (o_wb_sel[3]) wb_mem[wb_word_index][31:24] <= o_wb_wdata[31:24];
        wb_write_beats = wb_write_beats + 1;
      end else begin
        wb_read_beats = wb_read_beats + 1;
      end
    end
  end

  // Basic Wishbone protocol checks and burst-address/CTI checking.
  always @(posedge i_clk or negedge i_rst_n) begin
    if (!i_rst_n) begin
      burst_seq_active  <= 1'b0;
      burst_expected_addr <= 32'b0;
      burst_expected_we <= 1'b0;
    end else begin
      if (!(o_wb_cyc && o_wb_stb)) begin
        burst_seq_active <= 1'b0;
      end else begin
        if (o_wb_bte !== 2'b00)
          report_fail("Wishbone BTE must be linear (00)", o_wb_bte, 0);
        if (o_wb_sel === 4'b0000)
          report_fail("Wishbone SEL must be nonzero for an active beat", o_wb_sel, 1);
        if ((o_wb_cti !== 3'b000) && (o_wb_cti !== 3'b010) && (o_wb_cti !== 3'b111))
          report_fail("Illegal Wishbone CTI", o_wb_cti, 0);

        if (burst_seq_active) begin
          if (o_wb_addr !== burst_expected_addr)
            report_fail("Wishbone burst address is not incrementing by 4", o_wb_addr, burst_expected_addr);
          if (o_wb_we !== burst_expected_we)
            report_fail("Wishbone WE changed inside a burst", o_wb_we, burst_expected_we);
        end

        if (i_wb_ack) begin
          if (o_wb_cti == 3'b010) begin
            burst_seq_active   <= 1'b1;
            burst_expected_addr <= o_wb_addr + 32'd4;
            burst_expected_we <= o_wb_we;
          end else if (o_wb_cti == 3'b111) begin
            burst_seq_active <= 1'b0;
          end else if (o_wb_cti == 3'b000) begin
            if (burst_seq_active)
              report_fail("Classic cycle appeared before burst termination", o_wb_cti, 3'b111);
            burst_seq_active <= 1'b0;
          end
        end
      end
    end
  end

  function [3:0] byte_lane_mask;
    input [31:0] addr;
    input [2:0] size;
    begin
      case (size)
        3'b000: byte_lane_mask = (4'b0001 << addr[1:0]);
        3'b001: byte_lane_mask = addr[1] ? 4'b1100 : 4'b0011;
        default: byte_lane_mask = 4'b1111;
      endcase
    end
  endfunction

  function [31:0] expand_lane_mask;
    input [3:0] lanes;
    integer b;
    begin
      expand_lane_mask = 32'b0;
      for (b = 0; b < 4; b = b + 1)
        if (lanes[b]) expand_lane_mask = expand_lane_mask | (32'h000000ff << (8*b));
    end
  endfunction

  function [31:0] merge_word;
    input [31:0] old_word;
    input [31:0] new_word;
    input [3:0] lanes;
    reg [31:0] mask;
    begin
      mask = expand_lane_mask(lanes);
      merge_word = (old_word & ~mask) | (new_word & mask);
    end
  endfunction

  task report_fail;
    input [8*96-1:0] message;
    input [31:0] got;
    input [31:0] expected;
    begin
      failures = failures + 1;
      $display("FAIL @%0t: %0s | got=0x%08x expected=0x%08x", $time, message, got, expected);
    end
  endtask

  task report_pass;
    input [8*96-1:0] message;
    begin
      passes = passes + 1;
      $display("PASS @%0t: %0s", $time, message);
    end
  endtask

  // One serialized AHB transaction. Signals remain stable until the response
  // ready phase, as specified for this testbench.
  task ahb_transfer;
    input  [31:0] addr;
    input         we;
    input  [2:0]  size;
    input  [31:0] wdata;
    output [31:0] rdata;
    output integer wait_cycles;
    output        resp;
    integer timeout;
    begin
      @(negedge i_clk);
      i_ahb5_addr  = addr;
      i_ahb5_we    = we;
      i_ahb5_size  = size;
      i_ahb5_wdata = wdata;
      i_ahb5_trans = 2'b10;

      // First edge accepts/captures the address while REQ_STATE_ADDR is ready.
      @(posedge i_clk);
      #1;
      wait_cycles = 0;
      timeout = 0;

      // Wait for the completion-ready phase, not the initial address-ready phase.
      while ((o_ahb5_ready !== 1'b1) && (timeout < MAX_WAIT_CYCLES)) begin
        @(negedge i_clk);
        wait_cycles = wait_cycles + 1;
        timeout = timeout + 1;
      end

      if (timeout >= MAX_WAIT_CYCLES) begin
        report_fail("AHB transaction timed out waiting for READY", {31'b0,o_ahb5_ready}, 1);
        rdata = 32'hxxxxxxxx;
        resp = 1'b1;
      end else begin
        // A fast hit is detected just after a rising edge; move to the next
        // falling edge before dropping TRANS. A delayed response is detected
        // at a falling edge already. In either case, TRANS is low before the
        // response-sampling rising edge, preventing a duplicate bypass request.
        if (wait_cycles == 0)
          @(negedge i_clk);
        i_ahb5_trans = 2'b00;
        // Sample before DUT nonblocking state updates at this response edge.
        @(posedge i_clk);
        rdata = o_ahb5_rdata;
        resp  = o_ahb5_resp;
      end

      // Release the remaining control values and allow the controller to idle.
      @(negedge i_clk);
      i_ahb5_we    = 1'b0;
      i_ahb5_wdata = 32'b0;
      @(posedge i_clk);
      #1;
    end
  endtask

  task cpu_read;
    input [31:0] addr;
    input [2:0] size;
    input [8*64-1:0] label;
    output integer wait_cycles;
    reg [31:0] got;
    reg [31:0] expected;
    reg resp;
    reg [3:0] lanes;
    integer idx;
    begin
      idx = addr[17:2];
      lanes = byte_lane_mask(addr, size);
      expected = ref_mem[idx] & expand_lane_mask(lanes);
      ahb_transfer(addr, 1'b0, size, 32'b0, got, wait_cycles, resp);
      total_ahb_reads = total_ahb_reads + 1;
      if (resp !== 1'b0)
        report_fail("Unexpected AHB response/error on read", {31'b0,resp}, 0);
      if (got !== expected)
        report_fail(label, got, expected);
      else
        passes = passes + 1;
    end
  endtask

  task cpu_write;
    input [31:0] addr;
    input [2:0] size;
    input [31:0] wdata;
    input [8*64-1:0] label;
    output integer wait_cycles;
    reg [31:0] ignored_rdata;
    reg resp;
    reg [3:0] lanes;
    integer idx;
    begin
      ahb_transfer(addr, 1'b1, size, wdata, ignored_rdata, wait_cycles, resp);
      total_ahb_writes = total_ahb_writes + 1;
      if (resp !== 1'b0)
        report_fail("Unexpected AHB response/error on write", {31'b0,resp}, 0);
      idx = addr[17:2];
      lanes = byte_lane_mask(addr, size);
      ref_mem[idx] = merge_word(ref_mem[idx], wdata, lanes);
      passes = passes + 1;
    end
  endtask

  task wait_for_config;
    input [1:0] size_cfg;
    input [1:0] assoc_cfg;
    input [1:0] line_cfg;
    input        policy_cfg;
    integer timeout;
    reg [6:0] expected_cfg;
    reg [6:0] old_cfg;
    reg old_cache_on;
    begin
      expected_cfg = {size_cfg, assoc_cfg, line_cfg, policy_cfg};
      old_cfg = dut.conf_active;
      old_cache_on = dut.conf_cache_on;
      @(negedge i_clk);
      i_spr_cache_size      = size_cfg;
      i_spr_associativity   = assoc_cfg;
      i_spr_cache_line_size = line_cfg;
      i_spr_write_policy    = policy_cfg;
      timeout = 0;
      while (((dut.conf_active !== expected_cfg) || (dut.flush_pending !== 1'b0) ||
              (dut.flush_state !== 3'b000) || (dut.req_state !== 4'b0000)) &&
             (timeout < MAX_WAIT_CYCLES)) begin
        @(posedge i_clk);
        #1;
        timeout = timeout + 1;
        if (old_cache_on && (old_cfg !== expected_cfg) &&
            ((dut.flush_pending !== 1'b0) || (dut.flush_state !== 3'b000)) &&
            (dut.conf_active !== old_cfg))
          report_fail("Configuration changed before old cache flush completed", dut.conf_active, old_cfg);
      end
      if (timeout >= MAX_WAIT_CYCLES) begin
        $display("FATAL: timeout applying config size=%0d assoc=%0d line=%0d policy=%0d; active=%b flush_pending=%b flush_state=%b",
                 size_cfg, assoc_cfg, line_cfg, policy_cfg,
                 dut.conf_active, dut.flush_pending, dut.flush_state);
        $finish;
      end
      total_configs = total_configs + 1;
      $display("\n---- CONFIG %0d: size=%0dKB assoc=%0d line=%0dB policy=%0d ----",
               total_configs, (1 << size_cfg), assoc_cfg, (16 << line_cfg), policy_cfg);
    end
  endtask

  task flush_cache;
    integer timeout;
    begin
      @(negedge i_clk);
      i_spr_flush = 1'b1;
      @(posedge i_clk);
      #1;
      @(negedge i_clk);
      i_spr_flush = 1'b0;
      timeout = 0;
      while (((dut.flush_pending !== 1'b0) || (dut.flush_state !== 3'b000) ||
              (dut.req_state !== 4'b0000)) && (timeout < MAX_WAIT_CYCLES)) begin
        @(posedge i_clk);
        #1;
        timeout = timeout + 1;
      end
      if (timeout >= MAX_WAIT_CYCLES) begin
        report_fail("Cache flush timed out", dut.flush_state, 0);
        $finish;
      end
    end
  endtask

  task check_backing_word;
    input [31:0] addr;
    input [8*64-1:0] label;
    integer idx;
    begin
      idx = addr[17:2];
      if (wb_mem[idx] !== ref_mem[idx])
        report_fail(label, wb_mem[idx], ref_mem[idx]);
      else
        passes = passes + 1;
    end
  endtask

  // Check the specified latency/visibility contract for writes that are
  // known to hit a previously populated cache line. A write-back hit is
  // completed by the cache and must not wait for Wishbone. A write-through
  // hit must wait until its single-word Wishbone write has been acknowledged.
  task check_cached_write_behavior;
    input integer ways;
    input integer policy_cfg;
    input integer wait_cycles;
    input integer wb_writes_before;
    input [8*96-1:0] label;
    begin
      if (ways != 0) begin
        if (policy_cfg == 1'b0) begin
          if (wait_cycles != 0)
            report_fail(label, wait_cycles, 0);
          else
            passes = passes + 1;
          if (wb_write_beats != wb_writes_before)
            report_fail("Write-back cache hit unexpectedly wrote Wishbone",
                        wb_write_beats, wb_writes_before);
          else
            passes = passes + 1;
        end else begin
          if (wait_cycles <= 0)
            report_fail("Write-through cache hit did not wait for Wishbone ACK",
                        wait_cycles, 1);
          else
            passes = passes + 1;
          if (wb_write_beats != (wb_writes_before + 1))
            report_fail("Write-through cache hit did not issue exactly one WB write",
                        wb_write_beats, wb_writes_before + 1);
          else
            passes = passes + 1;
        end
      end
    end
  endtask

  task run_one_configuration;
    input [1:0] size_cfg;
    input [1:0] assoc_cfg;
    input [1:0] line_cfg;
    input        policy_cfg;
    integer wait_cycles;
    integer old_wb_reads;
    integer old_wb_writes;
    integer ways;
    integer cache_bytes;
    integer conflict_step;
    integer n;
    integer line_bytes;
    reg [31:0] base_addr;
    reg [31:0] conflict_base;
    reg [31:0] conflict_addr;
    reg [31:0] boundary_addr;
    reg [31:0] noncache_addr;
    reg [31:0] value;
    begin
      wait_for_config(size_cfg, assoc_cfg, line_cfg, policy_cfg);
      if (reconfig_check_pending) begin
        check_backing_word(reconfig_check_addr,
                           "Dirty data was not written back before reconfiguration completed");
        reconfig_check_pending = 1'b0;
      end

      base_addr     = 32'h00001000;
      conflict_base = 32'h00004000;
      line_bytes    = (16 << line_cfg);
      cache_bytes   = (1024 << size_cfg);
      ways          = (assoc_cfg == 2'b01) ? 1 :
                      (assoc_cfg == 2'b10) ? 2 :
                      (assoc_cfg == 2'b11) ? 4 : 0;
      conflict_step = (ways == 0) ? cache_bytes : (cache_bytes / ways);
      noncache_addr = 32'h80002000;

      // 1) Cold miss after reset/reconfiguration followed by a hit. The first
      // access must refill (or bypass when OFF); the warm hit must not access
      // Wishbone and must return in the first response cycle after acceptance.
      old_wb_reads = wb_read_beats;
      cpu_read(base_addr, 3'b010, "Cold word read returned wrong data", wait_cycles);
      if (wb_read_beats <= old_wb_reads)
        report_fail("First access after configuration did not miss/refill", wb_read_beats, old_wb_reads + 1);
      old_wb_reads = wb_read_beats;
      cpu_read(base_addr, 3'b010, "Warm word hit returned wrong data", wait_cycles);
      if (ways != 0) begin
        if (wait_cycles != 0)
          report_fail("Read hit stalled the CPU", wait_cycles, 0);
        else
          passes = passes + 1;
        if (wb_read_beats != old_wb_reads)
          report_fail("Read hit unexpectedly accessed Wishbone", wb_read_beats, old_wb_reads);
        else
          passes = passes + 1;
      end

      // 2) Partial writes and immediate read-after-write checks. Exercise all
      // four byte lanes and both aligned halfword positions. Write data is lane
      // positioned, matching the byte masks generated by the DUT.
      for (n = 0; n < 4; n = n + 1) begin
        value = (32'h000000a5 << (8*n));
        old_wb_writes = wb_write_beats;
        cpu_write(base_addr + n, 3'b000, value,
                  "Byte write transaction", wait_cycles);
        check_cached_write_behavior(ways, policy_cfg, wait_cycles, old_wb_writes,
                                    "Byte write-hit latency violates policy");
        if ((ways == 0) || (policy_cfg == 1'b1))
          check_backing_word(base_addr + n, "Write-through/bypass byte write not visible in backing memory");
        cpu_read(base_addr + n, 3'b000, "Byte read-after-write returned stale data", wait_cycles);
      end

      old_wb_writes = wb_write_beats;
      cpu_write(base_addr, 3'b001, 32'h0000beef,
                "Lower-halfword write transaction", wait_cycles);
      check_cached_write_behavior(ways, policy_cfg, wait_cycles, old_wb_writes,
                                  "Lower-halfword write-hit latency violates policy");
      if ((ways == 0) || (policy_cfg == 1'b1))
        check_backing_word(base_addr, "Write-through/bypass halfword write not visible in backing memory");
      cpu_read(base_addr, 3'b001, "Lower-halfword read-after-write returned stale data", wait_cycles);

      old_wb_writes = wb_write_beats;
      cpu_write(base_addr + 2, 3'b001, 32'hbeef0000,
                "Upper-halfword write transaction", wait_cycles);
      check_cached_write_behavior(ways, policy_cfg, wait_cycles, old_wb_writes,
                                  "Upper-halfword write-hit latency violates policy");
      if ((ways == 0) || (policy_cfg == 1'b1))
        check_backing_word(base_addr + 2, "Write-through/bypass halfword write not visible in backing memory");
      cpu_read(base_addr + 2, 3'b001, "Upper-halfword read-after-write returned stale data", wait_cycles);

      old_wb_writes = wb_write_beats;
      cpu_write(base_addr + 4, 3'b010, 32'h13579bdf,
                "Word write transaction", wait_cycles);
      check_cached_write_behavior(ways, policy_cfg, wait_cycles, old_wb_writes,
                                  "Word write-hit latency violates policy");
      if ((ways == 0) || (policy_cfg == 1'b1))
        check_backing_word(base_addr + 4, "Write-through/bypass word write not visible in backing memory");
      cpu_read(base_addr + 4, 3'b010, "Word read-after-write returned stale data", wait_cycles);

      // 3) Access the final word of a line and the first word of the next line.
      boundary_addr = base_addr + line_bytes - 4;
      cpu_read(boundary_addr, 3'b010, "Last word of cache line incorrect", wait_cycles);
      cpu_read(base_addr + line_bytes, 3'b010, "First word of next cache line incorrect", wait_cycles);

      // 4) Non-cacheable address (A[31]=1) must bypass the cache correctly.
      cpu_read(noncache_addr, 3'b010, "Non-cacheable bypass read incorrect", wait_cycles);
      cpu_write(noncache_addr + 4, 3'b010, 32'hc001d00d,
                "Non-cacheable bypass write", wait_cycles);
      cpu_read(noncache_addr + 4, 3'b010, "Non-cacheable bypass read-after-write stale", wait_cycles);

      // 5) Same-set conflict sequence. A dirty line is followed by enough
      // conflicting tags to force its replacement for direct/2-way/4-way modes.
      if (ways != 0) begin
        value = 32'ha5000000 | {24'b0,size_cfg,assoc_cfg,line_cfg,policy_cfg};
        cpu_write(conflict_base, 3'b010, value, "Conflict victim dirty write", wait_cycles);
        for (n = 1; n <= ways; n = n + 1) begin
          conflict_addr = conflict_base + (n * conflict_step);
          cpu_read(conflict_addr, 3'b010, "Conflicting line refill incorrect", wait_cycles);
        end
        cpu_read(conflict_base, 3'b010, "Read after dirty conflict eviction stale", wait_cycles);
        if ((policy_cfg == 1'b0) && (wb_mem[conflict_base[17:2]] !== ref_mem[conflict_base[17:2]]))
          report_fail("Dirty victim was not written back on eviction", wb_mem[conflict_base[17:2]], ref_mem[conflict_base[17:2]]);
      end

      // 6) Explicit flush must write back every dirty line and invalidate the
      // cache. Reads following the flush must refill the latest values.
      flush_cache;
      check_backing_word(base_addr, "Backing memory mismatch after flush (base)");
      check_backing_word(base_addr + 4, "Backing memory mismatch after flush (word)");
      check_backing_word(noncache_addr + 4, "Backing memory mismatch after flush (bypass)");
      if (ways != 0)
        check_backing_word(conflict_base, "Backing memory mismatch after flush (conflict victim)");
      old_wb_reads = wb_read_beats;
      cpu_read(base_addr + 4, 3'b010, "Read after flush returned stale data", wait_cycles);
      if (wb_read_beats <= old_wb_reads)
        report_fail("Read after flush did not miss/refill (line may remain valid)", wb_read_beats, old_wb_reads + 1);

      // Leave a fresh word dirty (for write-back caches) so the NEXT config
      // transition itself must perform the writeback before switching modes.
      reconfig_check_addr = base_addr + 8;
      value = 32'hd06f0000 | {24'b0,size_cfg,assoc_cfg,line_cfg,policy_cfg};
      cpu_write(reconfig_check_addr, 3'b010, value,
                "Dirty word staged for configuration-transition flush", wait_cycles);
      reconfig_check_pending = 1'b1;
    end
  endtask

  integer init_idx;
  integer cfg_size;
  integer cfg_assoc;
  integer cfg_line;
  integer cfg_policy;
  integer final_wait;
  reg [31:0] unused_data;
  reg unused_resp;

  initial begin
    i_clk = 1'b0;
    i_rst_n = 1'b0;

    i_ahb5_addr  = 32'b0;
    i_ahb5_we    = 1'b0;
    i_ahb5_trans = 2'b00;
    i_ahb5_size  = 3'b010;
    i_ahb5_wdata = 32'b0;

    // Match reset configuration: 8KB, direct-mapped, 16B line, write-through.
    i_spr_cache_size      = 2'b11;
    i_spr_associativity   = 2'b01;
    i_spr_cache_line_size = 2'b00;
    i_spr_write_policy    = 1'b1;
    i_spr_flush = 1'b0;
    inject_wb_error = 1'b0;

    failures = 0;
    passes = 0;
    total_configs = 0;
    total_ahb_reads = 0;
    total_ahb_writes = 0;
    wb_read_beats = 0;
    wb_write_beats = 0;
    wb_ack = 1'b0;
    wb_wait_count = 0;
    wb_delay_seed = 0;
    burst_seq_active = 1'b0;
    burst_expected_addr = 0;
    burst_expected_we = 0;
    reconfig_check_pending = 1'b0;
    reconfig_check_addr = 32'b0;

    // Deterministic contents in both the architectural and backing memories.
    for (init_idx = 0; init_idx < MEM_WORDS; init_idx = init_idx + 1) begin
      wb_mem[init_idx]  = 32'h6d2b79f5 ^ (init_idx * 32'h10204081);
      ref_mem[init_idx] = wb_mem[init_idx];
    end

    $dumpfile("data_cache_tb.vcd");
    $dumpvars(0, data_cache_tb);

    repeat (5) @(posedge i_clk);
    @(negedge i_clk);
    i_rst_n = 1'b1;

    // Wait for the power-on flush generated by the DUT to complete.
    wait_for_config(2'b11, 2'b01, 2'b00, 1'b1);

    // Exhaustive configuration matrix: 4 sizes x 4 associativities x
    // 4 line sizes x 2 write policies = 128 configurations.
    for (cfg_size = 0; cfg_size < 4; cfg_size = cfg_size + 1) begin
      for (cfg_assoc = 0; cfg_assoc < 4; cfg_assoc = cfg_assoc + 1) begin
        for (cfg_line = 0; cfg_line < 4; cfg_line = cfg_line + 1) begin
          for (cfg_policy = 0; cfg_policy < 2; cfg_policy = cfg_policy + 1) begin
            // Apply and test this configuration. The power-on configuration
            // was settled before entering the exhaustive matrix.
            run_one_configuration(cfg_size[1:0], cfg_assoc[1:0],
                                  cfg_line[1:0], cfg_policy[0]);
          end
        end
      end
    end

    // Drain the final staged dirty word; there is no following configuration
    // transition to trigger its flush.
    if (reconfig_check_pending) begin
      flush_cache;
      check_backing_word(reconfig_check_addr,
                         "Final dirty word was not written back by explicit flush");
      reconfig_check_pending = 1'b0;
    end

    $display("\n============================================================");
    $display("DATA CACHE TEST SUMMARY");
    $display("Configurations tested : %0d (expected 128)", total_configs - 1);
    $display("AHB reads             : %0d", total_ahb_reads);
    $display("AHB writes            : %0d", total_ahb_writes);
    $display("Wishbone read beats   : %0d", wb_read_beats);
    $display("Wishbone write beats  : %0d", wb_write_beats);
    $display("Checks passed         : %0d", passes);
    $display("Checks failed         : %0d", failures);
    if (failures == 0)
      $display("RESULT: PASS");
    else
      $display("RESULT: FAIL (see first failure messages above)");
    $display("============================================================\n");
    $finish;
  end

endmodule