`timescale 1ns/1ps

module tb_data_cache;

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
reg         i_wb_ack;
reg         i_wb_err;

reg  [1:0]  i_spr_cache_size;
reg  [1:0]  i_spr_associativity;
reg  [1:0]  i_spr_cache_line_size;
reg         i_spr_write_policy;

localparam REQ_STATE_ADDR            = 4'h0;
localparam REQ_STATE_CACHE           = 4'h1;
localparam REQ_STATE_LOOKUP          = 4'h2;
localparam REQ_STATE_EVICT           = 4'h3;
localparam REQ_STATE_BUS_WAIT        = 4'h4;
localparam REQ_STATE_REFILL          = 4'h5;
localparam REQ_STATE_UPDATE_META     = 4'h6;
localparam REQ_STATE_REDO_ADDR       = 4'h7;
localparam REQ_STATE_BUS_ERR         = 4'h8;
localparam REQ_STATE_STALL           = 4'h9;
localparam REQ_STATE_BYPASS_TRANSFER = 4'hA;
localparam REQ_STATE_BYPASS_RESPONSE = 4'hB;

localparam FLUSH_STATE_IDLE        = 3'h0;
localparam FLUSH_STATE_ADDR        = 3'h4;
localparam FLUSH_STATE_LOOKUP      = 3'h5;
localparam FLUSH_STATE_WRITEBACK   = 3'h6;
localparam FLUSH_STATE_UPDATE_META = 3'h7;

localparam CONF_OFF           = 2'b00;
localparam CONF_DIRECT_MAP    = 2'b01;
localparam CONF_2_WAY_SET     = 2'b10;
localparam CONF_4_WAY_SET     = 2'b11;
localparam CONF_WRITE_BACK    = 1'b0;
localparam CONF_WRITE_THROUGH = 1'b1;

localparam MAX_WORDS = 65536;
localparam MAX_WAIT  = 30000;

// testbench model
integer errors;
integer tests_run;
integer wb_reads;
integer wb_writes;
integer wb_ack_count;
integer wb_wait_cfg;
integer wb_wait_count;
integer wb_target_wait;
integer wb_random_wait_enable;
integer wb_random_wait_max;
reg [31:0] wb_prng_state;
reg wb_beat_seen;
reg [31:0] wb_model_addr;
reg [31:0] wb_model_wdata;
reg [3:0] wb_model_sel;
reg wb_model_we;
reg [2:0] wb_model_cti;
integer wb_random_wait_hist [0:7];
integer wb_random_beats;
integer wb_random_wait_cycles;
integer wb_error_beats;
integer err_countdown;
reg     err_armed;
integer touched_count;
integer req_stall_flush_cycles;
integer req_bypass_flush_cycles;
integer req_cacheable_stall_flush_cycles;
integer req_cacheable_bypass_flush_cycles;

reg [31:0] wb_mem  [0:MAX_WORDS-1];
reg [31:0] ref_mem [0:MAX_WORDS-1];
reg        touched[0:MAX_WORDS-1];

integer k;
integer idx;
integer side_effect_i;
reg [31:0] lane_mask;

data_cache dut (
  .i_clk(i_clk), .i_rst_n(i_rst_n),
  .i_ahb5_addr(i_ahb5_addr), .i_ahb5_we(i_ahb5_we),
  .i_ahb5_trans(i_ahb5_trans), .i_ahb5_size(i_ahb5_size),
  .i_ahb5_wdata(i_ahb5_wdata), .o_ahb5_rdata(o_ahb5_rdata),
  .o_ahb5_ready(o_ahb5_ready), .o_ahb5_resp(o_ahb5_resp),
  .o_wb_cyc(o_wb_cyc), .o_wb_stb(o_wb_stb), .o_wb_we(o_wb_we),
  .o_wb_bte(o_wb_bte), .o_wb_cti(o_wb_cti), .o_wb_sel(o_wb_sel),
  .o_wb_addr(o_wb_addr), .o_wb_wdata(o_wb_wdata),
  .i_wb_rdata(i_wb_rdata), .i_wb_ack(i_wb_ack), .i_wb_err(i_wb_err),
  .i_spr_cache_size(i_spr_cache_size),
  .i_spr_associativity(i_spr_associativity),
  .i_spr_cache_line_size(i_spr_cache_line_size),
  .i_spr_write_policy(i_spr_write_policy)
);

initial begin
  i_clk = 1'b0;
  forever #5 i_clk = ~i_clk;
end


// wishbone memory model
function [3:0] wb_model_make_sel;
  input [31:0] addr;
  input [2:0] size;
  begin
    case (size)
      3'b000: begin
        case (addr[1:0])
          2'b00: wb_model_make_sel = 4'b0001;
          2'b01: wb_model_make_sel = 4'b0010;
          2'b10: wb_model_make_sel = 4'b0100;
          default: wb_model_make_sel = 4'b1000;
        endcase
      end
      3'b001: wb_model_make_sel = addr[1] ? 4'b1100 : 4'b0011;
      default: wb_model_make_sel = 4'b1111;
    endcase
  end
endfunction

always @(*) begin
  if (o_wb_cyc && o_wb_stb)
    i_wb_rdata = wb_mem[{o_wb_addr[31], o_wb_addr[16:2]}];
  else
    i_wb_rdata = 32'h0000_0000;
end

always @(negedge i_clk) begin
  if (!i_rst_n) begin
    i_wb_ack = 1'b0;
    i_wb_err = 1'b0;
    wb_wait_count = 0;
    wb_target_wait = 0;
    wb_beat_seen = 1'b0;
  end else if (!(o_wb_cyc && o_wb_stb)) begin
    i_wb_ack = 1'b0;
    i_wb_err = 1'b0;
    wb_wait_count = 0;
    wb_beat_seen = 1'b0;
  end else if (i_wb_ack || i_wb_err) begin

    i_wb_ack = 1'b0;
    i_wb_err = 1'b0;
    wb_wait_count = 0;
    wb_beat_seen = 1'b0;
  end else begin
    if (!wb_beat_seen ||
        (o_wb_addr !== wb_model_addr) ||
        (o_wb_we !== wb_model_we) ||
        (o_wb_sel !== wb_model_sel) ||
        (o_wb_cti !== wb_model_cti) ||
        (o_wb_wdata !== wb_model_wdata)) begin
      wb_beat_seen = 1'b1;
      wb_model_addr = o_wb_addr;
      wb_model_we = o_wb_we;
      wb_model_sel = o_wb_sel;
      wb_model_cti = o_wb_cti;
      wb_model_wdata = o_wb_wdata;
      wb_wait_count = 0;
      if (wb_random_wait_enable != 0) begin

        wb_prng_state = wb_prng_state * 32'd1664525 + 32'd1013904223;
        wb_target_wait = wb_prng_state % (wb_random_wait_max + 1);
      end else begin
        wb_target_wait = wb_wait_cfg;
      end
    end

    if (wb_wait_count < wb_target_wait) begin
      i_wb_ack = 1'b0;
      i_wb_err = 1'b0;
      wb_wait_count = wb_wait_count + 1;
    end else if (err_armed && (err_countdown == 0)) begin
      i_wb_ack = 1'b0;
      i_wb_err = 1'b1;
      err_armed = 1'b0;
      wb_wait_count = 0;
      $display("%0t WB MODEL: injecting one-shot error at %08h (WE=%b, CTI=%b)",
               $time, o_wb_addr, o_wb_we, o_wb_cti);
    end else begin
      i_wb_ack = 1'b1;
      i_wb_err = 1'b0;
    end
  end
end

always @(posedge i_clk) begin
  if (!i_rst_n) begin
end else begin
    if (i_wb_err)
      wb_error_beats = wb_error_beats + 1;

    if (i_wb_ack) begin
      idx = {o_wb_addr[31], o_wb_addr[16:2]};

      if (o_wb_we) begin
        if (dut.wb_transfer_size > 1) begin
          if (o_wb_sel !== 4'b1111) begin
            $display("FAIL: cache-line writeback did not select all byte lanes addr=%08h sel=%b",
                     o_wb_addr, o_wb_sel);
            errors = errors + 1;
          end
          if (o_wb_wdata !== ref_mem[idx]) begin
            $display("FAIL: Wishbone writeback data mismatch addr=%08h got=%08h expected_ref=%08h offset=%0d time=%0t",
                     o_wb_addr, o_wb_wdata, ref_mem[idx], dut.wb_word_offset, $time);
            errors = errors + 1;
          end
        end else begin
          if (o_wb_addr !== dut.wb_transfer_base_addr) begin
            $display("FAIL: single-beat Wishbone write address mismatch got=%08h expected=%08h",
                     o_wb_addr, dut.wb_transfer_base_addr);
            errors = errors + 1;
          end
          if ((o_wb_wdata !== dut.req_wdata) ||
              (o_wb_wdata !== i_ahb5_wdata)) begin
            $display("FAIL: single-beat Wishbone write data mismatch addr=%08h got=%08h req_wdata=%08h AHB_wdata=%08h",
                     o_wb_addr, o_wb_wdata, dut.req_wdata, i_ahb5_wdata);
            errors = errors + 1;
          end
          if (o_wb_sel !== wb_model_make_sel(i_ahb5_addr, i_ahb5_size)) begin
            $display("FAIL: single-beat Wishbone byte select mismatch addr=%08h got=%b expected=%b",
                     o_wb_addr, o_wb_sel, wb_model_make_sel(i_ahb5_addr, i_ahb5_size));
            errors = errors + 1;
          end
        end

        lane_mask = {{8{o_wb_sel[3]}}, {8{o_wb_sel[2]}},
                     {8{o_wb_sel[1]}}, {8{o_wb_sel[0]}}};
        wb_mem[idx] = (wb_mem[idx] & ~lane_mask) |
                      (o_wb_wdata & lane_mask);
        wb_writes = wb_writes + 1;
      end else begin
        if (i_wb_rdata !== wb_mem[idx]) begin
          $display("FAIL: Wishbone read model data mismatch addr=%08h rdata=%08h memory=%08h",
                   o_wb_addr, i_wb_rdata, wb_mem[idx]);
          errors = errors + 1;
        end
        wb_reads = wb_reads + 1;
      end

      wb_ack_count = wb_ack_count + 1;
      if (wb_random_wait_enable != 0) begin
        wb_random_beats = wb_random_beats + 1;
        wb_random_wait_cycles = wb_random_wait_cycles + wb_wait_count;
        if ((wb_wait_count >= 0) && (wb_wait_count <= 7))
          wb_random_wait_hist[wb_wait_count] = wb_random_wait_hist[wb_wait_count] + 1;
      end
      if (err_armed && (err_countdown > 0))
        err_countdown = err_countdown - 1;
    end
  end
end

// utility functions and tasks
function [31:0] expand_sel;
  input [3:0] sel;
  begin
    expand_sel = {{8{sel[3]}}, {8{sel[2]}},
                  {8{sel[1]}}, {8{sel[0]}}};
  end
endfunction

function [3:0] make_sel;
  input [31:0] addr;
  input [2:0] size;
  begin
    case (size)
      3'b000: begin
        case (addr[1:0])
          2'b00: make_sel = 4'b0001;
          2'b01: make_sel = 4'b0010;
          2'b10: make_sel = 4'b0100;
          default: make_sel = 4'b1000;
        endcase
      end
      3'b001: begin
        if (addr[1]) make_sel = 4'b1100;
        else         make_sel = 4'b0011;
      end
      default: make_sel = 4'b1111;
    endcase
  end
endfunction

function [15:0] mem_index;
  input [31:0] addr;
  begin
    mem_index = {addr[31], addr[16:2]};
  end
endfunction

function [31:0] expected_read_word;
  input [31:0] addr;
  input [2:0] size;
  begin
    expected_read_word = ref_mem[mem_index(addr)] & expand_sel(make_sel(addr, size));
  end
endfunction

task update_reference;
  input [31:0] addr;
  input [2:0] size;
  input [31:0] data;
  reg [31:0] m;
  begin
    m = expand_sel(make_sel(addr, size));
    ref_mem[mem_index(addr)] = (ref_mem[mem_index(addr)] & ~m) | (data & m);
    if (!touched[mem_index(addr)]) begin
      touched[mem_index(addr)] = 1'b1;
      touched_count = touched_count + 1;
    end
  end
endtask

task arm_bus_error;
  input integer successful_beats_before_error;
  begin
    err_countdown = successful_beats_before_error;
    err_armed = 1'b1;
  end
endtask

task wait_cache_idle;
  integer timeout;
  begin
    timeout = 0;
    while (!((dut.req_state == REQ_STATE_ADDR) &&
             (dut.flush_state == FLUSH_STATE_IDLE) &&
             (dut.wb_state == 2'b00) &&
             (dut.flush_pending == 1'b0)) && (timeout < MAX_WAIT)) begin
      @(negedge i_clk);
      timeout = timeout + 1;
    end
    if (timeout >= MAX_WAIT) begin
      $display("FAIL: timeout waiting for cache idle: req=%h flush=%h wb=%h pending=%b",
               dut.req_state, dut.flush_state, dut.wb_state, dut.flush_pending);
      errors = errors + 1;
    end
  end
endtask

task set_config;
  input [1:0] size_code;
  input [1:0] assoc_code;
  input [1:0] line_code;
  input       policy;
  integer timeout;
  reg [6:0] wanted;
  begin
    wanted = {size_code, assoc_code, line_code, policy};
    @(negedge i_clk);
    i_spr_cache_size       = size_code;
    i_spr_associativity    = assoc_code;
    i_spr_cache_line_size  = line_code;
    i_spr_write_policy     = policy;
    timeout = 0;
    while (!((dut.conf_active === wanted) &&
             (dut.flush_pending === 1'b0) &&
             (dut.flush_state === FLUSH_STATE_IDLE) &&
             (dut.req_state === REQ_STATE_ADDR) &&
             (dut.wb_state === 2'b00)) && (timeout < MAX_WAIT)) begin
      @(negedge i_clk);
      timeout = timeout + 1;
    end
    if (timeout >= MAX_WAIT) begin
      $display("FAIL: configuration timeout wanted=%b active=%b pending=%b flush=%h req=%h",
               wanted, dut.conf_active, dut.flush_pending,
               dut.flush_state, dut.req_state);
      errors = errors + 1;
    end
  end
endtask

task ahb_transfer;
  input         we;
  input [31:0]  addr;
  input [2:0]   size;
  input [31:0]  wdata;
  output reg [31:0] rdata;
  output reg        resp;
  output integer    resp_cycles;
  integer timeout;
  reg done;
  begin
    rdata = 32'h0;
    resp = 1'b0;
    resp_cycles = 0;
    done = 1'b0;
    timeout = 0;

    @(negedge i_clk);
    while (dut.req_state !== REQ_STATE_ADDR) @(negedge i_clk);
    i_ahb5_addr  = addr;
    i_ahb5_we    = we;
    i_ahb5_size  = size;
    i_ahb5_trans = 2'b10;
    i_ahb5_wdata = 32'h0;

    @(posedge i_clk);
    #1 i_ahb5_trans = 2'b00;

    @(negedge i_clk);
    if (we) i_ahb5_wdata = wdata;
    else    i_ahb5_wdata = 32'h0;

    while (!done && (timeout < MAX_WAIT)) begin
      #1;
      if (o_ahb5_resp === 1'b1) begin
        resp = 1'b1;
        resp_cycles = resp_cycles + 1;
      end
      if (o_ahb5_ready === 1'b1) begin
        rdata = o_ahb5_rdata;
        if (o_ahb5_resp === 1'b1) resp = 1'b1;
        done = 1'b1;
      end else begin
        @(negedge i_clk);
      end
      timeout = timeout + 1;
    end

    if (!done) begin
      $display("FAIL: AHB timeout we=%b addr=%08h size=%0d req=%h flush=%h wb=%h",
               we, addr, size, dut.req_state, dut.flush_state, dut.wb_state);
      errors = errors + 1;
    end else begin
      @(posedge i_clk);
      #1;
    end

    i_ahb5_trans = 2'b00;
    i_ahb5_wdata = 32'h0;
    i_ahb5_we    = 1'b0;
    if (we && !resp && done)
      update_reference(addr, size, wdata);
    tests_run = tests_run + 1;
  end
endtask

task expect_read;
  input [31:0] addr;
  input [2:0] size;
  reg [31:0] got;
  reg err;
  integer resp_n;
  reg [31:0] exp;
  begin
    exp = expected_read_word(addr, size);
    ahb_transfer(1'b0, addr, size, 32'h0, got, err, resp_n);
    if (err) begin
      $display("FAIL: unexpected AHB read error addr=%08h", addr);
      errors = errors + 1;
    end else if (got !== exp) begin
      $display("FAIL: read mismatch addr=%08h size=%0d got=%08h expected=%08h req=%h",
               addr, size, got, exp, dut.req_state);
      errors = errors + 1;
    end
  end
endtask

task expect_write;
  input [31:0] addr;
  input [2:0] size;
  input [31:0] data;
  reg [31:0] ignored;
  reg err;
  integer resp_n;
  begin
    ahb_transfer(1'b1, addr, size, data, ignored, err, resp_n);
    if (err) begin
      $display("FAIL: unexpected AHB write error addr=%08h data=%08h", addr, data);
      errors = errors + 1;
    end
  end
endtask

task expect_error_read;
  input [31:0] addr;
  input [2:0] size;
  reg [31:0] ignored;
  reg err;
  integer resp_n;
  begin
    ahb_transfer(1'b0, addr, size, 32'h0, ignored, err, resp_n);
    if (!err) begin
      $display("FAIL: expected AHB read error addr=%08h", addr);
      errors = errors + 1;
    end
    if (resp_n != 2) begin
      $display("FAIL: expected two-cycle AHB response, observed %0d cycles addr=%08h",
               resp_n, addr);
      errors = errors + 1;
    end
  end
endtask

task expect_error_write;
  input [31:0] addr;
  input [2:0] size;
  input [31:0] data;
  reg [31:0] ignored;
  reg err;
  integer resp_n;
  begin
    ahb_transfer(1'b1, addr, size, data, ignored, err, resp_n);
    if (!err) begin
      $display("FAIL: expected AHB write error addr=%08h", addr);
      errors = errors + 1;
    end
    if (resp_n != 2) begin
      $display("FAIL: expected two-cycle AHB response, observed %0d cycles addr=%08h",
               resp_n, addr);
      errors = errors + 1;
    end
  end
endtask

task pipelined_cached_reads;
  input [31:0] addr1;
  input [31:0] addr2;
  reg [31:0] got1;
  reg [31:0] got2;
  integer timeout;
  begin
    expect_read(addr1, 3'b010);
    expect_read(addr2, 3'b010);
    @(negedge i_clk);
    while (dut.req_state !== REQ_STATE_ADDR) @(negedge i_clk);
    i_ahb5_addr = addr1;
    i_ahb5_we = 1'b0;
    i_ahb5_size = 3'b010;
    i_ahb5_trans = 2'b10;
    @(posedge i_clk);
    #1 i_ahb5_trans = 2'b00;

    @(negedge i_clk);
    if (o_ahb5_ready !== 1'b1) begin
      $display("FAIL: first pipelined cache read was not ready");
      errors = errors + 1;
    end
    got1 = o_ahb5_rdata;
    i_ahb5_addr = addr2;
    i_ahb5_we = 1'b0;
    i_ahb5_size = 3'b010;
    i_ahb5_trans = 2'b10;
    @(posedge i_clk);
    #1 i_ahb5_trans = 2'b00;

    @(negedge i_clk);
    got2 = o_ahb5_rdata;
    if (o_ahb5_ready !== 1'b1) begin
      $display("FAIL: second pipelined cache read was not ready");
      errors = errors + 1;
    end
    if (got1 !== expected_read_word(addr1, 3'b010)) begin
      $display("FAIL: first pipelined read data got=%08h expected=%08h",
               got1, expected_read_word(addr1, 3'b010));
      errors = errors + 1;
    end
    if (got2 !== expected_read_word(addr2, 3'b010)) begin
      $display("FAIL: second pipelined read data got=%08h expected=%08h",
               got2, expected_read_word(addr2, 3'b010));
      errors = errors + 1;
    end
    @(posedge i_clk);
    #1;
    i_ahb5_trans = 2'b00;
    tests_run = tests_run + 2;
  end
endtask

task pipelined_bypass_to_cache;
  input [31:0] bypass_addr;
  input [31:0] cache_addr;
  reg [31:0] first_data;
  reg [31:0] second_data;
  integer timeout;
  begin
    expect_read(cache_addr, 3'b010);
    @(negedge i_clk);
    while (dut.req_state !== REQ_STATE_ADDR) @(negedge i_clk);
    i_ahb5_addr = bypass_addr;
    i_ahb5_we = 1'b0;
    i_ahb5_size = 3'b010;
    i_ahb5_trans = 2'b10;
    @(posedge i_clk);
    #1 i_ahb5_trans = 2'b00;

    timeout = 0;
    while ((dut.req_state !== REQ_STATE_BYPASS_RESPONSE) && (timeout < MAX_WAIT)) begin
      @(negedge i_clk);
      timeout = timeout + 1;
    end
    if (timeout >= MAX_WAIT) begin
      $display("FAIL: timeout waiting for BYPASS_RESPONSE in pipelined bypass test");
      errors = errors + 1;
    end else begin
      first_data = o_ahb5_rdata;
      if (o_ahb5_ready !== 1'b1) begin
        $display("FAIL: bypass response not ready during pipeline test");
        errors = errors + 1;
      end
      if (first_data !== expected_read_word(bypass_addr, 3'b010)) begin
        $display("FAIL: bypass pipeline first data got=%08h expected=%08h",
                 first_data, expected_read_word(bypass_addr, 3'b010));
        errors = errors + 1;
      end
      i_ahb5_addr = cache_addr;
      i_ahb5_we = 1'b0;
      i_ahb5_size = 3'b010;
      i_ahb5_trans = 2'b10;
      @(posedge i_clk);
      #1 i_ahb5_trans = 2'b00;
      @(negedge i_clk);
      second_data = o_ahb5_rdata;
      if ((o_ahb5_ready !== 1'b1) ||
          (second_data !== expected_read_word(cache_addr, 3'b010))) begin
        $display("FAIL: cache read after bypass response got=%08h expected=%08h ready=%b",
                 second_data, expected_read_word(cache_addr, 3'b010), o_ahb5_ready);
        errors = errors + 1;
      end
      @(posedge i_clk);
      #1;
      tests_run = tests_run + 1;
    end
    i_ahb5_trans = 2'b00;
    i_ahb5_we = 1'b0;
  end
endtask

task pipelined_bypass_reads;
  input [31:0] addr1;
  input [31:0] addr2;
  reg [31:0] first_data;
  reg [31:0] second_data;
  integer timeout;
  begin
    @(negedge i_clk);
    while (dut.req_state !== REQ_STATE_ADDR) @(negedge i_clk);
    i_ahb5_addr = addr1;
    i_ahb5_we = 1'b0;
    i_ahb5_size = 3'b010;
    i_ahb5_trans = 2'b10;
    @(posedge i_clk);
    #1 i_ahb5_trans = 2'b00;
    timeout = 0;
    while ((dut.req_state !== REQ_STATE_BYPASS_RESPONSE) && (timeout < MAX_WAIT)) begin
      @(negedge i_clk);
      timeout = timeout + 1;
    end
    if (timeout >= MAX_WAIT) begin
      $display("FAIL: timeout waiting for first BYPASS_RESPONSE in bypass-pair test");
      errors = errors + 1;
    end else begin
      first_data = o_ahb5_rdata;
      if (first_data !== expected_read_word(addr1, 3'b010)) begin
        $display("FAIL: first bypass-pair read got=%08h expected=%08h",
                 first_data, expected_read_word(addr1, 3'b010));
        errors = errors + 1;
      end
      i_ahb5_addr = addr2;
      i_ahb5_we = 1'b0;
      i_ahb5_size = 3'b010;
      i_ahb5_trans = 2'b10;
      @(posedge i_clk);
      #1 i_ahb5_trans = 2'b00;
      timeout = 0;
      while ((dut.req_state !== REQ_STATE_BYPASS_RESPONSE) && (timeout < MAX_WAIT)) begin
        @(negedge i_clk);
        timeout = timeout + 1;
      end
      if (timeout >= MAX_WAIT) begin
        $display("FAIL: timeout waiting for second BYPASS_RESPONSE in bypass-pair test");
        errors = errors + 1;
      end else begin
        second_data = o_ahb5_rdata;
        if ((o_ahb5_ready !== 1'b1) ||
            (second_data !== expected_read_word(addr2, 3'b010))) begin
          $display("FAIL: second bypass-pair read got=%08h expected=%08h ready=%b",
                   second_data, expected_read_word(addr2, 3'b010), o_ahb5_ready);
          errors = errors + 1;
        end
        @(posedge i_clk);
        #1;
        tests_run = tests_run + 2;
      end
    end
    i_ahb5_trans = 2'b00;
    i_ahb5_we = 1'b0;
  end
endtask

task compare_all_backing;
  integer n;
  integer bad;
  begin
    bad = 0;

    for (n = 0; n < MAX_WORDS; n = n + 1) begin
      if (wb_mem[n] !== ref_mem[n]) begin
        if (bad < 20)
          $display("FAIL: full-memory mismatch word=%0d addr=%08h got=%08h expected=%08h",
                   n, (n << 2), wb_mem[n], ref_mem[n]);
        bad = bad + 1;
      end
    end
    if (bad != 0) begin
      $display("FAIL: %0d memory words differ after final flush", bad);
      errors = errors + bad;
    end else begin
      $display("PASS: all %0d modeled memory words match after final flush", MAX_WORDS);
    end
  end
endtask

// reference model and fsm checks
reg ref_conf_cache_on;
reg ref_conf_write_through;
reg [5:0] ref_nb_word_bits;
reg [5:0] ref_nb_line_bits;
reg [5:0] ref_nb_mem_id_bits;
reg [5:0] ref_nb_tag_bits;
reg [31:0] ref_mask_addr_tag;
reg [31:0] ref_mask_addr_mem_id;
reg [31:0] ref_mask_addr_line;
reg [31:0] ref_mask_addr_word;
reg [31:0] ref_mask_meta_repl;
reg [31:0] ref_lookup_tag [0:3];
reg ref_lookup_valid [0:3];
reg ref_lookup_dirty [0:3];
reg ref_lookup_hit [0:3];
reg [5:0] ref_lookup_repl;
reg [8:0] ref_meta_lookup_addr [0:3];
reg [8:0] ref_data_lookup_addr [0:3];
reg        ref_data_update_we [0:3];
reg [8:0]  ref_data_update_addr [0:3];
reg [31:0] ref_data_update_in [0:3];
reg        ref_meta_update_we [0:3];
reg [8:0]  ref_meta_update_addr [0:3];
reg [31:0] ref_meta_update_in [0:3];
reg [3:0] ref_ahb_byte_sel;
reg ref_req_capture;
reg ref_req_pending_transfer;
reg ref_req_cacheable_addr;
reg ref_req_cache_start;
reg ref_req_bypass_start;
reg ref_req_stall_start;
reg ref_req_write_through;
reg [1:0] ref_req_mem_id;
reg [1:0] ref_mem_id;
reg ref_req_hit;
reg [1:0] ref_req_hit_mem_id;
reg ref_req_miss_dirty;
reg ref_wb_transfer_done;
reg ref_wb_bus_err;
reg ref_wb_idle;
reg ref_flush_init;
reg ref_flush_line_dirty;
reg [1:0] ref_flush_line_dirty_mem_id;
reg ref_flush_writeback_start;
reg ref_flush_done;
reg ref_flush_writeback;
reg ref_ahb5_ready;
reg [31:0] ref_ahb5_rdata;
reg ref_o_wb_cyc;
reg ref_o_wb_stb;
reg ref_o_wb_we;
reg [1:0] ref_o_wb_bte;
reg [2:0] ref_o_wb_cti;
reg [3:0] ref_o_wb_sel;
reg [31:0] ref_o_wb_addr;
reg [31:0] ref_o_wb_wdata;
reg [3:0] ref_req_next;
reg [2:0] ref_flush_next;
integer ref_req_branch;
integer ref_flush_branch;

integer req_transition_count [0:143];
integer flush_transition_count[0:63];
integer req_state_cycles[0:11];
integer flush_state_cycles[0:7];
integer req_branch_count[0:31];
integer flush_branch_count[0:9];
integer a;
integer b;
integer cov_i;
integer li;
integer ref_bank_i;
integer pre_req_state;
integer pre_flush_state;
integer pre_req_next;
integer pre_flush_next;
integer pre_req_branch;
integer pre_flush_branch;
reg [1:0] pre_req_miss_mem_id;
reg [1:0] exp_req_miss_mem_id;
reg exp_req_write_through_err;
reg exp_req_refill_err;
reg [6:0] exp_conf_active;
reg exp_flush_pending;
reg [8:0] exp_flush_line;
reg [31:0] exp_req_addr_tag;
reg [31:0] exp_req_addr_mem_id;
reg [31:0] exp_req_addr_line;
reg [31:0] exp_req_addr_word;
reg [31:0] exp_req_data_mask;
reg exp_req_we;
reg exp_req_wdata_valid;
reg [31:0] exp_req_wdata_;
reg exp_ahb5_resp;

always @(*) begin
  ref_conf_cache_on = (dut.conf_active[4:3] != CONF_OFF);
  ref_conf_write_through = dut.conf_active[0];

  ref_nb_word_bits = 6'd2 + dut.conf_active[2:1];
  case (dut.conf_active[4:3])
    CONF_DIRECT_MAP: ref_nb_mem_id_bits = 6'd2;
    CONF_2_WAY_SET:   ref_nb_mem_id_bits = 6'd1;
    default:     ref_nb_mem_id_bits = 6'd0;
  endcase
  ref_nb_line_bits = 6'd4 + dut.conf_active[6:5] - dut.conf_active[2:1];
  ref_nb_tag_bits = 6'd32 - (ref_nb_mem_id_bits + ref_nb_line_bits +
                             ref_nb_word_bits + 6'd2);
  ref_mask_addr_tag = 32'hFFFFFFFF <<
                      (ref_nb_mem_id_bits + ref_nb_line_bits + ref_nb_word_bits + 6'd2);
  ref_mask_addr_mem_id = ((32'b1 << ref_nb_mem_id_bits) - 1'b1) <<
                         (ref_nb_line_bits + ref_nb_word_bits + 6'd2);
  ref_mask_addr_line = ((32'b1 << ref_nb_line_bits) - 1'b1) <<
                       (ref_nb_word_bits + 6'd2);
  ref_mask_addr_word = ((32'b1 << ref_nb_word_bits) - 1'b1) << 2;
  case (i_ahb5_size)
    3'b000: begin
      case (i_ahb5_addr[1:0])
        2'b00: ref_ahb_byte_sel = 4'b0001;
        2'b01: ref_ahb_byte_sel = 4'b0010;
        2'b10: ref_ahb_byte_sel = 4'b0100;
        default: ref_ahb_byte_sel = 4'b1000;
      endcase
    end
    3'b001: ref_ahb_byte_sel = i_ahb5_addr[1] ? 4'b1100 : 4'b0011;
    default: ref_ahb_byte_sel = 4'b1111;
  endcase

  ref_mask_meta_repl = (dut.conf_active[4:3] == CONF_2_WAY_SET) ? 32'b100 :
                       (dut.conf_active[4:3] == CONF_4_WAY_SET) ? 32'b1100 : 32'b0;
  for (li = 0; li < 4; li = li + 1) begin
    ref_lookup_tag[li] = dut.meta_lookup_out[li] & ref_mask_addr_tag;
    ref_lookup_valid[li] = ((dut.meta_lookup_out[li] & 32'b1) === 32'b1);
    ref_lookup_dirty[li] = ref_lookup_valid[li] &
                           ((dut.meta_lookup_out[li] & 32'b10) === 32'b10);
    ref_lookup_hit[li] = ref_lookup_valid[li] &
                         (ref_lookup_tag[li] === dut.req_addr_tag);
  end
  ref_lookup_repl = ((dut.meta_lookup_out[0] & ref_mask_meta_repl) >> 2);

  ref_req_pending_transfer = (dut.req_state == REQ_STATE_STALL) ? 1'b1 : i_ahb5_trans[1];
  ref_req_cacheable_addr = (dut.req_state == REQ_STATE_STALL) ?
                           ~dut.req_addr_tag[31] : ~i_ahb5_addr[31];
  ref_req_cache_start = ref_req_pending_transfer & ref_req_cacheable_addr &
                        ref_conf_cache_on & ~dut.flush_pending;
  ref_req_bypass_start = ref_req_pending_transfer & ~ref_req_cache_start &
                         ~dut.flush_writeback & ref_wb_idle &
                         ~(ref_req_cacheable_addr & ref_conf_cache_on &
                           ~ref_conf_write_through & dut.flush_pending);
  ref_req_stall_start = ref_req_pending_transfer & ~ref_req_cache_start &
                        ~ref_req_bypass_start;
  ref_req_write_through = dut.req_we & ~dut.req_addr_tag[31] &
                          ref_conf_cache_on & ref_conf_write_through;

  ref_req_mem_id = (dut.req_addr_mem_id >>
                   (ref_nb_line_bits + ref_nb_word_bits + 6'd2)) & 2'b11;
  ref_req_hit = 1'b0;
  ref_req_hit_mem_id = 2'b00;
  case (dut.conf_active[4:3])
    CONF_DIRECT_MAP: begin
      ref_req_hit = ref_lookup_hit[ref_req_mem_id];
      if (ref_lookup_hit[ref_req_mem_id]) ref_req_hit_mem_id = ref_req_mem_id;
    end
    CONF_2_WAY_SET: begin
      ref_req_hit = ref_lookup_hit[{1'b0,ref_req_mem_id[0]}] |
                    ref_lookup_hit[{1'b1,ref_req_mem_id[0]}];
      if (ref_lookup_hit[{1'b0,ref_req_mem_id[0]}])
        ref_req_hit_mem_id = {1'b0,ref_req_mem_id[0]};
      else if (ref_lookup_hit[{1'b1,ref_req_mem_id[0]}])
        ref_req_hit_mem_id = {1'b1,ref_req_mem_id[0]};
    end
    CONF_4_WAY_SET: begin
      ref_req_hit = ref_lookup_hit[0] | ref_lookup_hit[1] |
                    ref_lookup_hit[2] | ref_lookup_hit[3];
      if (ref_lookup_hit[0]) ref_req_hit_mem_id = 2'd0;
      else if (ref_lookup_hit[1]) ref_req_hit_mem_id = 2'd1;
      else if (ref_lookup_hit[2]) ref_req_hit_mem_id = 2'd2;
      else if (ref_lookup_hit[3]) ref_req_hit_mem_id = 2'd3;
    end
    default: begin
      ref_req_hit = 1'b0;
      ref_req_hit_mem_id = 2'b00;
    end
  endcase

  ref_req_capture = ((dut.req_state == REQ_STATE_ADDR) & ref_req_pending_transfer) |
                    ((dut.req_state == REQ_STATE_CACHE) & ~ref_req_write_through &
                     ref_req_hit & ref_req_pending_transfer) |
                    ((dut.req_state == REQ_STATE_BYPASS_RESPONSE) & ref_req_pending_transfer);

  ref_req_miss_dirty = 1'b0;
  if (dut.req_state == REQ_STATE_LOOKUP)
    ref_req_miss_dirty = ref_lookup_dirty[dut.req_miss_mem_id];

  ref_wb_transfer_done = (dut.wb_state == 2'b10) &
                         (dut.wb_word_offset == (dut.wb_transfer_size - 1'b1)) & i_wb_ack;
  ref_wb_bus_err = i_wb_err | (dut.req_state == REQ_STATE_BUS_ERR);
  ref_wb_idle = (dut.wb_state == 2'b00);

  ref_flush_init = 1'b0;
  ref_flush_line_dirty = 1'b0;
  ref_flush_line_dirty_mem_id = 2'b00;
  ref_flush_writeback_start = 1'b0;
  ref_flush_done = 1'b0;
  if (dut.flush_state == FLUSH_STATE_IDLE) begin
    ref_flush_init = dut.flush_pending &
                     ((dut.req_state == REQ_STATE_ADDR) |
                      (dut.req_state == REQ_STATE_STALL) |
                      (dut.req_state == REQ_STATE_BYPASS_RESPONSE));
  end else begin
    ref_flush_line_dirty = ~ref_conf_write_through &
                           (ref_lookup_dirty[0] | ref_lookup_dirty[1] |
                            ref_lookup_dirty[2] | ref_lookup_dirty[3]);
    if (ref_lookup_dirty[0]) ref_flush_line_dirty_mem_id = 2'd0;
    else if (ref_lookup_dirty[1]) ref_flush_line_dirty_mem_id = 2'd1;
    else if (ref_lookup_dirty[2]) ref_flush_line_dirty_mem_id = 2'd2;
    else if (ref_lookup_dirty[3]) ref_flush_line_dirty_mem_id = 2'd3;
    ref_flush_writeback_start = ref_flush_line_dirty &
                                ((dut.req_state == REQ_STATE_ADDR) |
                                 (dut.req_state == REQ_STATE_STALL));
    ref_flush_done = (dut.flush_state == FLUSH_STATE_LOOKUP) &
                     (dut.flush_line == ((32'b1 << ref_nb_line_bits) - 1'b1)) &
                     ~ref_flush_line_dirty;
  end
  ref_flush_writeback = ((dut.flush_state == FLUSH_STATE_LOOKUP) & ref_flush_writeback_start) |
                        (dut.flush_state == FLUSH_STATE_WRITEBACK);

  ref_mem_id = 2'b00;
  if ((dut.flush_state == FLUSH_STATE_LOOKUP) ||
      (dut.flush_state == FLUSH_STATE_WRITEBACK) ||
      (dut.flush_state == FLUSH_STATE_UPDATE_META))
    ref_mem_id = ref_flush_line_dirty_mem_id;
  else if ((dut.req_state == REQ_STATE_CACHE) ||
           ((dut.req_state == REQ_STATE_BUS_ERR) && dut.req_write_through_err))
    ref_mem_id = ref_req_hit_mem_id;
  else if ((dut.req_state == REQ_STATE_LOOKUP) ||
           (dut.req_state == REQ_STATE_EVICT) ||
           (dut.req_state == REQ_STATE_REFILL) ||
           (dut.req_state == REQ_STATE_UPDATE_META) ||
           ((dut.req_state == REQ_STATE_BUS_ERR) && dut.req_refill_err))
    ref_mem_id = dut.req_miss_mem_id;

  for (ref_bank_i = 0; ref_bank_i < 4; ref_bank_i = ref_bank_i + 1) begin
    ref_meta_lookup_addr[ref_bank_i] = 9'b0;
    ref_data_lookup_addr[ref_bank_i] = 9'b0;
    ref_data_update_we[ref_bank_i] = 1'b0;
    ref_data_update_addr[ref_bank_i] = 9'b0;
    ref_data_update_in[ref_bank_i] = 32'b0;
    ref_meta_update_we[ref_bank_i] = 1'b0;
    ref_meta_update_addr[ref_bank_i] = 9'b0;
    ref_meta_update_in[ref_bank_i] = 32'b0;

    if ((dut.flush_state == FLUSH_STATE_ADDR) ||
        ((dut.flush_state == FLUSH_STATE_LOOKUP) && ref_flush_line_dirty) ||
        (dut.flush_state == FLUSH_STATE_WRITEBACK) ||
        (dut.flush_state == FLUSH_STATE_UPDATE_META)) begin
      ref_meta_lookup_addr[ref_bank_i] = dut.flush_line;
      ref_data_lookup_addr[ref_bank_i] = (dut.flush_line << ref_nb_word_bits);
    end else if ((dut.flush_state == FLUSH_STATE_LOOKUP) && !ref_flush_line_dirty) begin
      ref_meta_lookup_addr[ref_bank_i] = dut.flush_line + 1'b1;
      ref_data_lookup_addr[ref_bank_i] = ((dut.flush_line + 1'b1) << ref_nb_word_bits);
    end else if ((dut.req_state == REQ_STATE_ADDR) ||
                 ((dut.req_state == REQ_STATE_CACHE) && ref_req_hit) ||
                 (dut.req_state == REQ_STATE_BYPASS_RESPONSE)) begin
      ref_meta_lookup_addr[ref_bank_i] =
        ((i_ahb5_addr & ref_mask_addr_line) >> (ref_nb_word_bits + 6'd2));
      ref_data_lookup_addr[ref_bank_i] =
        ((i_ahb5_addr & (ref_mask_addr_line | ref_mask_addr_word)) >> 2);
    end else begin
      ref_meta_lookup_addr[ref_bank_i] =
        (dut.req_addr_line >> (ref_nb_word_bits + 6'd2));
      ref_data_lookup_addr[ref_bank_i] =
        ((dut.req_addr_line | dut.req_addr_word) >> 2);
    end
  end

  if ((dut.req_state == REQ_STATE_CACHE) && dut.req_we && ref_req_hit) begin
    ref_data_update_addr[ref_mem_id] =
      ((dut.req_addr_line | dut.req_addr_word) >> 2);
    ref_data_update_we[ref_mem_id] = 1'b1;
    ref_data_update_in[ref_mem_id] =
      (dut.req_wdata & dut.req_data_mask) |
      (dut.data_lookup_out[ref_mem_id] & ~dut.req_data_mask);
  end else if (dut.req_state == REQ_STATE_EVICT) begin
    ref_data_update_addr[ref_mem_id] =
      (dut.req_addr_line >> 2) + dut.wb_word_offset +
      ((i_wb_ack) ? 9'b1 : 9'b0);
  end else if ((dut.req_state == REQ_STATE_REFILL) && i_wb_ack) begin
    ref_data_update_addr[ref_mem_id] =
      (dut.req_addr_line >> 2) + dut.wb_word_offset;
    ref_data_update_we[ref_mem_id] = 1'b1;
    ref_data_update_in[ref_mem_id] = i_wb_rdata;
  end else if (dut.flush_state == FLUSH_STATE_WRITEBACK) begin
    ref_data_update_addr[ref_mem_id] =
      (dut.flush_line << ref_nb_word_bits) + dut.wb_word_offset +
      ((i_wb_ack) ? 9'b1 : 9'b0);
  end

  if ((dut.req_state == REQ_STATE_CACHE) && ref_req_hit && dut.req_we &&
      !ref_lookup_dirty[ref_mem_id] && !ref_req_write_through) begin
    ref_meta_update_addr[ref_mem_id] =
      (dut.req_addr_line >> (ref_nb_word_bits + 6'd2));
    ref_meta_update_we[ref_mem_id] = 1'b1;
    ref_meta_update_in[ref_mem_id] =
      dut.meta_lookup_out[ref_mem_id] | 32'h0000_0002;
  end else if ((dut.req_state == REQ_STATE_LOOKUP) &&
               ((dut.conf_active[4:3] == CONF_2_WAY_SET) ||
                (dut.conf_active[4:3] == CONF_4_WAY_SET))) begin
    ref_meta_update_addr[0] = (dut.req_addr_line >> (ref_nb_word_bits + 6'd2));
    ref_meta_update_we[0] = 1'b1;
    ref_meta_update_in[0] =
      (dut.meta_lookup_out[0] & ~ref_mask_meta_repl) |
      ({(ref_lookup_repl + 6'b1), 2'b00} & ref_mask_meta_repl);
  end else if (dut.req_state == REQ_STATE_UPDATE_META) begin
    ref_meta_update_addr[ref_mem_id] =
      (dut.req_addr_line >> (ref_nb_word_bits + 6'd2));
    ref_meta_update_we[ref_mem_id] = 1'b1;
    ref_meta_update_in[ref_mem_id] = dut.req_addr_tag |
      {((ref_mem_id == 2'b00) ? ref_lookup_repl : 6'b0), 1'b0, 1'b1};
  end else if ((dut.req_state == REQ_STATE_BUS_ERR) &&
               (dut.req_write_through_err || dut.req_refill_err)) begin
    ref_meta_update_addr[ref_mem_id] =
      (dut.req_addr_line >> (ref_nb_word_bits + 6'd2));
    ref_meta_update_we[ref_mem_id] = 1'b1;
    ref_meta_update_in[ref_mem_id] =
      {((ref_mem_id == 2'b00) ? ref_lookup_repl : 6'b0), 1'b0, 1'b0};
  end else if ((dut.flush_state == FLUSH_STATE_LOOKUP) && !ref_flush_line_dirty) begin
    for (ref_bank_i = 0; ref_bank_i < 4; ref_bank_i = ref_bank_i + 1) begin
      ref_meta_update_addr[ref_bank_i] = dut.flush_line;
      ref_meta_update_we[ref_bank_i] = 1'b1;
      ref_meta_update_in[ref_bank_i] = 32'b0;
    end
  end else if (dut.flush_state == FLUSH_STATE_UPDATE_META) begin
    ref_meta_update_addr[ref_mem_id] = dut.flush_line;
    ref_meta_update_we[ref_mem_id] = 1'b1;
    ref_meta_update_in[ref_mem_id] = 32'b0;
  end

  ref_o_wb_cyc = (dut.wb_state == 2'b10);
  ref_o_wb_stb = (dut.wb_state == 2'b10);
  ref_o_wb_we = 1'b0;
  ref_o_wb_bte = 2'b00;
  ref_o_wb_cti = 3'b000;
  ref_o_wb_sel = 4'b0000;
  ref_o_wb_addr = 32'b0;
  ref_o_wb_wdata = 32'b0;
  if (dut.wb_state == 2'b10) begin
    ref_o_wb_we = dut.wb_transfer_we;
    ref_o_wb_sel = dut.wb_transfer_byte_sel;
    if (dut.wb_transfer_size > 1) begin
      ref_o_wb_cti = (dut.wb_word_offset < (dut.wb_transfer_size - 1'b1)) ?
                     3'b010 : 3'b111;
      ref_o_wb_addr = dut.wb_transfer_base_addr |
                      {dut.wb_word_offset, 2'b00};
      if (dut.wb_transfer_we)
        ref_o_wb_wdata = dut.data_update_out[ref_mem_id];
    end else begin
      ref_o_wb_cti = 3'b000;
      ref_o_wb_addr = dut.wb_transfer_base_addr;
      if (dut.wb_transfer_we)
        ref_o_wb_wdata = dut.req_wdata;
    end
  end

  ref_ahb5_ready = (dut.req_state == REQ_STATE_ADDR) |
                   ((dut.req_state == REQ_STATE_CACHE) & ref_req_hit & ~ref_req_write_through) |
                   (dut.req_state == REQ_STATE_BYPASS_RESPONSE);
  ref_ahb5_rdata = 32'b0;
  if ((dut.req_state == REQ_STATE_CACHE) & ref_req_hit & ~dut.req_we)
    ref_ahb5_rdata = dut.data_lookup_out[ref_mem_id] & dut.req_data_mask;
  else if ((dut.req_state == REQ_STATE_BYPASS_RESPONSE) & ~dut.req_we)
    ref_ahb5_rdata = dut.req_rdata & dut.req_data_mask;

  case (dut.req_state)
    REQ_STATE_ADDR:
      ref_req_next = ref_req_cache_start ? REQ_STATE_CACHE :
                     ref_req_bypass_start ? REQ_STATE_BYPASS_TRANSFER :
                     ref_req_stall_start ? REQ_STATE_STALL : REQ_STATE_ADDR;
    REQ_STATE_CACHE:
      ref_req_next = ref_req_write_through ? REQ_STATE_BYPASS_TRANSFER :
                     ~ref_req_hit ? REQ_STATE_LOOKUP :
                     ref_req_cache_start ? REQ_STATE_CACHE :
                     ref_req_bypass_start ? REQ_STATE_BYPASS_TRANSFER :
                     ref_req_stall_start ? REQ_STATE_STALL : REQ_STATE_ADDR;
    REQ_STATE_LOOKUP:
      ref_req_next = ref_req_miss_dirty ? REQ_STATE_EVICT : REQ_STATE_REFILL;
    REQ_STATE_EVICT:
      ref_req_next = ref_wb_bus_err ? REQ_STATE_BUS_ERR :
                     ref_wb_transfer_done ? REQ_STATE_BUS_WAIT : REQ_STATE_EVICT;
    REQ_STATE_BUS_WAIT: ref_req_next = REQ_STATE_REFILL;
    REQ_STATE_REFILL:
      ref_req_next = ref_wb_bus_err ? REQ_STATE_BUS_ERR :
                     ref_wb_transfer_done ? REQ_STATE_UPDATE_META : REQ_STATE_REFILL;
    REQ_STATE_UPDATE_META: ref_req_next = REQ_STATE_REDO_ADDR;
    REQ_STATE_REDO_ADDR: ref_req_next = REQ_STATE_CACHE;
    REQ_STATE_BUS_ERR: ref_req_next = REQ_STATE_ADDR;
    REQ_STATE_STALL:
      ref_req_next = ref_req_cache_start ? REQ_STATE_REDO_ADDR :
                     ref_req_bypass_start ? REQ_STATE_BYPASS_TRANSFER : REQ_STATE_STALL;
    REQ_STATE_BYPASS_TRANSFER:
      ref_req_next = ref_wb_bus_err ? REQ_STATE_BUS_ERR :
                     ref_wb_transfer_done ? REQ_STATE_BYPASS_RESPONSE : REQ_STATE_BYPASS_TRANSFER;
    REQ_STATE_BYPASS_RESPONSE:
      ref_req_next = ref_req_cache_start ? REQ_STATE_CACHE :
                     ref_req_bypass_start ? REQ_STATE_BYPASS_TRANSFER :
                     ref_req_stall_start ? REQ_STATE_STALL : REQ_STATE_ADDR;
    default: ref_req_next = REQ_STATE_ADDR;
  endcase

  case (dut.flush_state)
    FLUSH_STATE_IDLE: ref_flush_next = ref_flush_init ? FLUSH_STATE_ADDR : FLUSH_STATE_IDLE;
    FLUSH_STATE_ADDR: ref_flush_next = FLUSH_STATE_LOOKUP;
    FLUSH_STATE_LOOKUP: ref_flush_next = ref_flush_writeback_start ? FLUSH_STATE_WRITEBACK :
                                ref_flush_done ? FLUSH_STATE_IDLE : FLUSH_STATE_LOOKUP;
    FLUSH_STATE_WRITEBACK: ref_flush_next = ref_wb_bus_err ? FLUSH_STATE_ADDR :
                                   ref_wb_transfer_done ? FLUSH_STATE_UPDATE_META : FLUSH_STATE_WRITEBACK;
    FLUSH_STATE_UPDATE_META: ref_flush_next = FLUSH_STATE_ADDR;
    default: ref_flush_next = FLUSH_STATE_IDLE;
  endcase

  ref_req_branch = -1;
  case (dut.req_state)
    REQ_STATE_ADDR: ref_req_branch = ref_req_cache_start ? 0 :
                               ref_req_bypass_start ? 1 :
                               ref_req_stall_start ? 2 : 3;
    REQ_STATE_CACHE: ref_req_branch = ref_req_write_through ? 4 :
                                ~ref_req_hit ? 5 :
                                ref_req_cache_start ? 6 :
                                ref_req_bypass_start ? 7 :
                                ref_req_stall_start ? 8 : 9;
    REQ_STATE_LOOKUP: ref_req_branch = ref_req_miss_dirty ? 10 : 11;
    REQ_STATE_EVICT: ref_req_branch = ref_wb_bus_err ? 12 :
                                ref_wb_transfer_done ? 13 : 14;
    REQ_STATE_BUS_WAIT: ref_req_branch = 15;
    REQ_STATE_REFILL: ref_req_branch = ref_wb_bus_err ? 16 :
                                 ref_wb_transfer_done ? 17 : 18;
    REQ_STATE_UPDATE_META: ref_req_branch = 19;
    REQ_STATE_REDO_ADDR: ref_req_branch = 20;
    REQ_STATE_BUS_ERR: ref_req_branch = 21;
    REQ_STATE_STALL: ref_req_branch = ref_req_cache_start ? 22 :
                                ref_req_bypass_start ? 23 : 24;
    REQ_STATE_BYPASS_TRANSFER: ref_req_branch = ref_wb_bus_err ? 25 :
                                          ref_wb_transfer_done ? 26 : 27;
    REQ_STATE_BYPASS_RESPONSE: ref_req_branch = ref_req_cache_start ? 28 :
                                          ref_req_bypass_start ? 29 :
                                          ref_req_stall_start ? 30 : 31;
    default: ref_req_branch = -1;
  endcase

  ref_flush_branch = -1;
  case (dut.flush_state)
    FLUSH_STATE_IDLE: ref_flush_branch = ref_flush_init ? 0 : 1;
    FLUSH_STATE_ADDR: ref_flush_branch = 2;
    FLUSH_STATE_LOOKUP: ref_flush_branch = ref_flush_writeback_start ? 3 :
                                  ref_flush_done ? 4 : 5;
    FLUSH_STATE_WRITEBACK: ref_flush_branch = ref_wb_bus_err ? 6 :
                                     ref_wb_transfer_done ? 7 : 8;
    FLUSH_STATE_UPDATE_META: ref_flush_branch = 9;
    default: ref_flush_branch = -1;
  endcase
end

initial begin
  for (a = 0; a < 12; a = a + 1) begin
    req_state_cycles[a] = 0;
    for (b = 0; b < 12; b = b + 1)
      req_transition_count[a * 12 + b] = 0;
  end
  for (a = 0; a < 8; a = a + 1) begin
    flush_state_cycles[a] = 0;
    for (b = 0; b < 8; b = b + 1)
      flush_transition_count[a * 8 + b] = 0;
  end
  for (cov_i = 0; cov_i < 32; cov_i = cov_i + 1)
    req_branch_count[cov_i] = 0;
  for (cov_i = 0; cov_i < 10; cov_i = cov_i + 1)
    flush_branch_count[cov_i] = 0;
end

always @(posedge i_clk) begin
  if (!i_rst_n) begin
end else begin
    pre_req_state = dut.req_state;
    pre_flush_state = dut.flush_state;
    pre_req_next = ref_req_next;
    pre_flush_next = ref_flush_next;
    pre_req_branch = ref_req_branch;
    pre_flush_branch = ref_flush_branch;

    pre_req_miss_mem_id = dut.req_miss_mem_id;
    exp_req_miss_mem_id = dut.req_miss_mem_id;
    if ((dut.req_state == REQ_STATE_CACHE) && !ref_req_hit) begin
      case (dut.conf_active[4:3])
        CONF_DIRECT_MAP: exp_req_miss_mem_id = ref_req_mem_id;
        CONF_2_WAY_SET:   exp_req_miss_mem_id = {ref_lookup_repl[0], ref_req_mem_id[0]};
        CONF_4_WAY_SET:   exp_req_miss_mem_id = ref_lookup_repl[1:0];
        default:     exp_req_miss_mem_id = dut.req_miss_mem_id;
      endcase
    end
    exp_req_write_through_err = 1'b0;
    exp_req_refill_err = 1'b0;
    if ((dut.req_state == REQ_STATE_BYPASS_TRANSFER) && i_wb_err &&
        ref_req_write_through && ref_req_hit && (dut.flush_state == FLUSH_STATE_IDLE))
      exp_req_write_through_err = 1'b1;
    else if ((dut.req_state == REQ_STATE_REFILL) && i_wb_err)
      exp_req_refill_err = 1'b1;

    exp_conf_active = dut.conf_active;
    if (dut.flush_done ||
        (!dut.flush_pending && !ref_conf_cache_on &&
         (dut.conf_active != {i_spr_cache_size, i_spr_associativity,
                             i_spr_cache_line_size, i_spr_write_policy})))
      exp_conf_active = {i_spr_cache_size, i_spr_associativity,
                         i_spr_cache_line_size, i_spr_write_policy};
    exp_flush_pending = dut.flush_pending;
    if (ref_conf_cache_on &&
        (dut.conf_active != {i_spr_cache_size, i_spr_associativity,
                             i_spr_cache_line_size, i_spr_write_policy}))
      exp_flush_pending = 1'b1;
    if (dut.flush_done) exp_flush_pending = 1'b0;
    exp_flush_line = dut.flush_line;
    if ((dut.flush_state == FLUSH_STATE_LOOKUP) && !ref_flush_line_dirty)
      exp_flush_line = dut.flush_line + 1'b1;
    if (dut.flush_done) exp_flush_line = 9'b0;

    exp_req_addr_tag = dut.req_addr_tag;
    exp_req_addr_mem_id = dut.req_addr_mem_id;
    exp_req_addr_line = dut.req_addr_line;
    exp_req_addr_word = dut.req_addr_word;
    exp_req_data_mask = dut.req_data_mask;
    exp_req_we = dut.req_we;
    exp_req_wdata_valid = 1'b0;
    exp_req_wdata_ = dut.req_wdata_;
    if (ref_req_capture) begin
      exp_req_addr_tag = i_ahb5_addr & ref_mask_addr_tag;
      exp_req_addr_mem_id = i_ahb5_addr & ref_mask_addr_mem_id;
      exp_req_addr_line = i_ahb5_addr & ref_mask_addr_line;
      exp_req_addr_word = i_ahb5_addr & ref_mask_addr_word;
      exp_req_data_mask = {{8{ref_ahb_byte_sel[3]}},
                           {8{ref_ahb_byte_sel[2]}},
                           {8{ref_ahb_byte_sel[1]}},
                           {8{ref_ahb_byte_sel[0]}}};
      exp_req_we = i_ahb5_we;
      if (i_ahb5_we) exp_req_wdata_valid = 1'b1;
    end
    if (dut.req_wdata_valid) exp_req_wdata_ = i_ahb5_wdata;
    exp_ahb5_resp = ref_wb_bus_err & (dut.flush_state != FLUSH_STATE_WRITEBACK);

    for (side_effect_i = 0; side_effect_i < 4; side_effect_i = side_effect_i + 1) begin
      if (dut.meta_lookup_addr[side_effect_i] !== ref_meta_lookup_addr[side_effect_i] ||
          dut.data_lookup_addr[side_effect_i] !== ref_data_lookup_addr[side_effect_i]) begin
        $display("FAIL: RAM lookup address mismatch bank=%0d meta=%h/%h data=%h/%h at %0t",
                 side_effect_i, dut.meta_lookup_addr[side_effect_i],
                 ref_meta_lookup_addr[side_effect_i], dut.data_lookup_addr[side_effect_i],
                 ref_data_lookup_addr[side_effect_i], $time);
        errors = errors + 1;
      end
      if (dut.data_update_we[side_effect_i] !== ref_data_update_we[side_effect_i] ||
          dut.data_update_addr[side_effect_i] !== ref_data_update_addr[side_effect_i] ||
          dut.data_update_in[side_effect_i] !== ref_data_update_in[side_effect_i]) begin
        $display("FAIL: data RAM update mismatch bank=%0d WE=%b/%b ADDR=%h/%h DATA=%h/%h at %0t",
                 side_effect_i, dut.data_update_we[side_effect_i],
                 ref_data_update_we[side_effect_i], dut.data_update_addr[side_effect_i],
                 ref_data_update_addr[side_effect_i], dut.data_update_in[side_effect_i],
                 ref_data_update_in[side_effect_i], $time);
        errors = errors + 1;
      end
      if (dut.meta_update_we[side_effect_i] !== ref_meta_update_we[side_effect_i] ||
          dut.meta_update_addr[side_effect_i] !== ref_meta_update_addr[side_effect_i] ||
          dut.meta_update_in[side_effect_i] !== ref_meta_update_in[side_effect_i]) begin
        $display("FAIL: metadata RAM update mismatch bank=%0d WE=%b/%b ADDR=%h/%h DATA=%h/%h at %0t",
                 side_effect_i, dut.meta_update_we[side_effect_i],
                 ref_meta_update_we[side_effect_i], dut.meta_update_addr[side_effect_i],
                 ref_meta_update_addr[side_effect_i], dut.meta_update_in[side_effect_i],
                 ref_meta_update_in[side_effect_i], $time);
        errors = errors + 1;
      end
    end

    if (o_wb_cyc !== ref_o_wb_cyc || o_wb_stb !== ref_o_wb_stb ||
        o_wb_we !== ref_o_wb_we || o_wb_bte !== ref_o_wb_bte ||
        o_wb_cti !== ref_o_wb_cti || o_wb_sel !== ref_o_wb_sel ||
        o_wb_addr !== ref_o_wb_addr || o_wb_wdata !== ref_o_wb_wdata) begin
      $display("FAIL: Wishbone output mux mismatch at %0t", $time);
      errors = errors + 1;
    end
    if (o_ahb5_ready !== ref_ahb5_ready) begin
      $display("FAIL: AHB HREADY equation mismatch got=%b expected=%b at %0t",
               o_ahb5_ready, ref_ahb5_ready, $time); errors = errors + 1;
    end
    if (o_ahb5_rdata !== ref_ahb5_rdata) begin
      $display("FAIL: AHB RDATA gating/mask mismatch got=%08h expected=%08h at %0t",
               o_ahb5_rdata, ref_ahb5_rdata, $time); errors = errors + 1;
    end
    if (dut.conf_nb_word_bits !== ref_nb_word_bits ||
        dut.conf_nb_line_bits !== ref_nb_line_bits ||
        dut.conf_nb_mem_id_bits !== ref_nb_mem_id_bits ||
        dut.conf_nb_tag_bits !== ref_nb_tag_bits) begin
      $display("FAIL: active address geometry mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.mask_addr_tag !== ref_mask_addr_tag ||
        dut.mask_addr_mem_id !== ref_mask_addr_mem_id ||
        dut.mask_addr_line !== ref_mask_addr_line ||
        dut.mask_addr_word !== ref_mask_addr_word) begin
      $display("FAIL: DUT address mask mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.ahb5_byte_sel !== ref_ahb_byte_sel) begin
      $display("FAIL: AHB byte select mismatch at %0t", $time); errors = errors + 1;
    end
    for (side_effect_i = 0; side_effect_i < 4; side_effect_i = side_effect_i + 1) begin
      if (dut.lookup_tag[side_effect_i] !== ref_lookup_tag[side_effect_i] ||
          dut.lookup_valid[side_effect_i] !== ref_lookup_valid[side_effect_i] ||
          dut.lookup_dirty[side_effect_i] !== ref_lookup_dirty[side_effect_i] ||
          dut.lookup_hit[side_effect_i] !== ref_lookup_hit[side_effect_i]) begin
        $display("FAIL: metadata lookup decode mismatch bank=%0d at %0t",
                 side_effect_i, $time); errors = errors + 1;
      end
    end
    if (dut.lookup_repl !== ref_lookup_repl) begin
      $display("FAIL: replacement metadata decode mismatch at %0t", $time);
      errors = errors + 1;
    end
    if (dut.req_pending_transfer !== ref_req_pending_transfer) begin
      $display("FAIL: req_pending_transfer mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.req_cacheable_addr !== ref_req_cacheable_addr) begin
      $display("FAIL: req_cacheable_addr mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.req_cache_start !== ref_req_cache_start) begin
      $display("FAIL: req_cache_start mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.req_bypass_start !== ref_req_bypass_start) begin
      $display("FAIL: req_bypass_start mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.req_stall_start !== ref_req_stall_start) begin
      $display("FAIL: req_stall_start mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.req_write_through !== ref_req_write_through) begin
      $display("FAIL: req_write_through mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.req_mem_id !== ref_req_mem_id) begin
      $display("FAIL: req_mem_id mismatch got=%b expected=%b at %0t",
               dut.req_mem_id, ref_req_mem_id, $time); errors = errors + 1;
    end
    if (dut.mem_id !== ref_mem_id) begin
      $display("FAIL: shared mem_id selector mismatch got=%b expected=%b at %0t",
               dut.mem_id, ref_mem_id, $time); errors = errors + 1;
    end
    if (dut.req_hit !== ref_req_hit) begin
      $display("FAIL: req_hit mismatch got=%b expected=%b at %0t",
               dut.req_hit, ref_req_hit, $time); errors = errors + 1;
    end
    if (dut.req_hit_mem_id !== ref_req_hit_mem_id) begin
      $display("FAIL: req_hit_mem_id mismatch got=%b expected=%b at %0t",
               dut.req_hit_mem_id, ref_req_hit_mem_id, $time); errors = errors + 1;
    end
    if (dut.req_miss_dirty !== ref_req_miss_dirty) begin
      $display("FAIL: req_miss_dirty mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.wb_transfer_done !== ref_wb_transfer_done) begin
      $display("FAIL: wb_transfer_done mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.wb_bus_err !== ref_wb_bus_err) begin
      $display("FAIL: wb_bus_err mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.wb_idle !== ref_wb_idle) begin
      $display("FAIL: wb_idle mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.flush_init !== ref_flush_init) begin
      $display("FAIL: flush_init mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.flush_line_dirty !== ref_flush_line_dirty) begin
      $display("FAIL: flush_line_dirty mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.flush_line_dirty_mem_id !== ref_flush_line_dirty_mem_id) begin
      $display("FAIL: flush_line_dirty_mem_id mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.flush_writeback_start !== ref_flush_writeback_start) begin
      $display("FAIL: flush_writeback_start mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.flush_done !== ref_flush_done) begin
      $display("FAIL: flush_done mismatch at %0t", $time); errors = errors + 1;
    end
    if (dut.flush_writeback !== ref_flush_writeback) begin
      $display("FAIL: flush_writeback mismatch at %0t", $time); errors = errors + 1;
    end

    #1;
    if (dut.req_state !== pre_req_next[3:0]) begin
      $display("FAIL: request FSM equation mismatch: state=%h expected next=%h actual=%h at %0t",
               pre_req_state[3:0], pre_req_next[3:0], dut.req_state, $time);
      errors = errors + 1;
    end
    if (dut.flush_state !== pre_flush_next[2:0]) begin
      $display("FAIL: flush FSM equation mismatch: state=%h expected next=%h actual=%h at %0t",
               pre_flush_state[2:0], pre_flush_next[2:0], dut.flush_state, $time);
      errors = errors + 1;
    end
    if (dut.req_miss_mem_id !== exp_req_miss_mem_id) begin
      $display("FAIL: req_miss_mem_id update mismatch old=%b expected=%b actual=%b at %0t",
               pre_req_miss_mem_id, exp_req_miss_mem_id, dut.req_miss_mem_id, $time);
      errors = errors + 1;
    end
    if (dut.req_addr_tag !== exp_req_addr_tag ||
        dut.req_addr_mem_id !== exp_req_addr_mem_id ||
        dut.req_addr_line !== exp_req_addr_line ||
        dut.req_addr_word !== exp_req_addr_word ||
        dut.req_data_mask !== exp_req_data_mask ||
        dut.req_we !== exp_req_we ||
        dut.req_wdata_valid !== exp_req_wdata_valid ||
        dut.req_wdata_ !== exp_req_wdata_) begin
      $display("FAIL: captured AHB request registers differ from independent decode at %0t", $time);
      errors = errors + 1;
    end
    if (dut.req_write_through_err !== exp_req_write_through_err) begin
      $display("FAIL: req_write_through_err update mismatch expected=%b actual=%b flush=%h at %0t",
               exp_req_write_through_err, dut.req_write_through_err,
               dut.flush_state, $time);
      errors = errors + 1;
    end
    if (dut.req_refill_err !== exp_req_refill_err) begin
      $display("FAIL: req_refill_err update mismatch expected=%b actual=%b at %0t",
               exp_req_refill_err, dut.req_refill_err, $time);
      errors = errors + 1;
    end
    if (dut.conf_active !== exp_conf_active) begin
      $display("FAIL: conf_active update mismatch expected=%b actual=%b at %0t",
               exp_conf_active, dut.conf_active, $time);
      errors = errors + 1;
    end
    if (dut.flush_pending !== exp_flush_pending) begin
      $display("FAIL: flush_pending update mismatch expected=%b actual=%b at %0t",
               exp_flush_pending, dut.flush_pending, $time);
      errors = errors + 1;
    end
    if (dut.flush_line !== exp_flush_line) begin
      $display("FAIL: flush_line update mismatch expected=%h actual=%h at %0t",
               exp_flush_line, dut.flush_line, $time);
      errors = errors + 1;
    end
    if (o_ahb5_resp !== exp_ahb5_resp) begin
      $display("FAIL: AHB HRESP register mismatch expected=%b actual=%b at %0t",
               exp_ahb5_resp, o_ahb5_resp, $time);
      errors = errors + 1;
    end

    if ((pre_req_state >= 0) && (pre_req_state < 12)) begin
      req_state_cycles[pre_req_state] = req_state_cycles[pre_req_state] + 1;
      if ((dut.req_state < 12) && (dut.req_state !== pre_req_state[3:0]))
        req_transition_count[pre_req_state * 12 + dut.req_state] =
          req_transition_count[pre_req_state * 12 + dut.req_state] + 1;
      if ((pre_req_branch >= 0) && (pre_req_branch < 32))
        req_branch_count[pre_req_branch] = req_branch_count[pre_req_branch] + 1;
    end
    if ((pre_flush_state >= 0) && (pre_flush_state < 8)) begin
      flush_state_cycles[pre_flush_state] = flush_state_cycles[pre_flush_state] + 1;
      if ((dut.flush_state < 8) && (dut.flush_state !== pre_flush_state[2:0]))
        flush_transition_count[pre_flush_state * 8 + dut.flush_state] =
          flush_transition_count[pre_flush_state * 8 + dut.flush_state] + 1;
      if ((pre_flush_branch >= 0) && (pre_flush_branch < 10))
        flush_branch_count[pre_flush_branch] = flush_branch_count[pre_flush_branch] + 1;
    end
  end
end

// wishbone checks
reg prev_wb_active;
reg prev_wb_ack;
reg prev_wb_err;
reg [31:0] prev_wb_addr;
reg [31:0] prev_wb_data;
reg [3:0]  prev_wb_sel;
reg        prev_wb_we;
reg [2:0]  prev_wb_cti;

always @(posedge i_clk) begin
  if (i_rst_n) begin
    if (o_wb_cyc !== o_wb_stb) begin
      $display("FAIL: Wishbone CYC/STB mismatch at %0t", $time);
      errors = errors + 1;
    end
    if (i_wb_ack && i_wb_err) begin
      $display("FAIL: Wishbone ACK and ERR asserted together at %0t", $time);
      errors = errors + 1;
    end
    if ((i_wb_ack || i_wb_err) && !(o_wb_cyc && o_wb_stb)) begin
      $display("FAIL: Wishbone ACK/ERR without an active CYC/STB at %0t", $time);
      errors = errors + 1;
    end
    if (o_wb_cyc && o_wb_stb) begin
      if (o_wb_addr[1:0] !== 2'b00) begin
        $display("FAIL: unaligned Wishbone word address=%08h at %0t", o_wb_addr, $time);
        errors = errors + 1;
      end
      if (o_wb_sel === 4'b0000) begin
        $display("FAIL: active Wishbone transfer has zero byte select at %0t", $time);
        errors = errors + 1;
      end
      if (o_wb_bte !== 2'b00) begin
        $display("FAIL: unsupported BTE=%b", o_wb_bte);
        errors = errors + 1;
      end
      if (!((o_wb_cti == 3'b000) || (o_wb_cti == 3'b010) ||
            (o_wb_cti == 3'b111))) begin
        $display("FAIL: invalid CTI=%b", o_wb_cti);
        errors = errors + 1;
      end
    end
    if (prev_wb_active && !prev_wb_ack && !prev_wb_err) begin
      if (!(o_wb_cyc && o_wb_stb) ||
          (o_wb_addr !== prev_wb_addr) ||
          (o_wb_we !== prev_wb_we) ||
          (o_wb_wdata !== prev_wb_data) ||
          (o_wb_sel !== prev_wb_sel) ||
          (o_wb_cti !== prev_wb_cti)) begin
        $display("FAIL: Wishbone request changed while stalled at %0t", $time);
        errors = errors + 1;
      end
    end
    prev_wb_active = (o_wb_cyc && o_wb_stb);
    prev_wb_ack = i_wb_ack;
    prev_wb_err = i_wb_err;
    prev_wb_addr = o_wb_addr;
    prev_wb_data = o_wb_wdata;
    prev_wb_sel = o_wb_sel;
    prev_wb_we = o_wb_we;
    prev_wb_cti = o_wb_cti;
  end else begin
    prev_wb_active = 1'b0;
    prev_wb_ack = 1'b0;
    prev_wb_err = 1'b0;
  end
end

reg wb_seq_active;
reg wb_seq_burst;
reg [31:0] wb_seq_expected_addr;
integer wb_burst_beats;
integer wb_classic_beats;
integer wb_seq_expected_beats;
integer wb_seq_beat_count;
always @(posedge i_clk) begin
  if (!i_rst_n) begin
    wb_seq_active = 1'b0;
    wb_seq_burst = 1'b0;
    wb_seq_expected_addr = 32'b0;
    wb_burst_beats = 0;
    wb_classic_beats = 0;
    wb_seq_expected_beats = 0;
    wb_seq_beat_count = 0;
  end else begin
    if (o_wb_cyc && o_wb_stb) begin
      if (!wb_seq_active) begin
        wb_seq_active = 1'b1;
        wb_seq_expected_addr = o_wb_addr;
        wb_seq_burst = (o_wb_cti != 3'b000);

        wb_seq_expected_beats = (dut.wb_transfer_size > 1) ?
                                (1 << (2 + dut.conf_active[2:1])) : 1;
        if (dut.wb_transfer_size > 1 &&
            (dut.wb_transfer_size != wb_seq_expected_beats)) begin
          $display("FAIL: DUT Wishbone burst length=%0d, configuration requires %0d words",
                   dut.wb_transfer_size, wb_seq_expected_beats);
          errors = errors + 1;
        end
        wb_seq_beat_count = 0;
        if (o_wb_cti == 3'b111) begin
          $display("FAIL: burst starts directly with END_BURST at %0t", $time);
          errors = errors + 1;
        end
      end
      if (o_wb_addr !== wb_seq_expected_addr) begin
        $display("FAIL: Wishbone beat address mismatch got=%08h expected=%08h at %0t",
                 o_wb_addr, wb_seq_expected_addr, $time);
        errors = errors + 1;
      end
      if (wb_seq_burst && (o_wb_cti == 3'b000)) begin
        $display("FAIL: burst unexpectedly changed to CLASSIC at %0t", $time);
        errors = errors + 1;
      end
      if (!wb_seq_burst && (o_wb_cti != 3'b000)) begin
        $display("FAIL: single-beat transfer used non-CLASSIC CTI at %0t", $time);
        errors = errors + 1;
      end
      if (i_wb_ack) begin
        wb_seq_beat_count = wb_seq_beat_count + 1;
        if (wb_seq_beat_count > wb_seq_expected_beats) begin
          $display("FAIL: too many acknowledged Wishbone beats: got=%0d expected=%0d addr=%08h",
                   wb_seq_beat_count, wb_seq_expected_beats, o_wb_addr);
          errors = errors + 1;
        end
        if (wb_seq_burst) begin
          wb_burst_beats = wb_burst_beats + 1;
          if (o_wb_cti == 3'b111) begin
            if (wb_seq_beat_count != wb_seq_expected_beats) begin
              $display("FAIL: END_BURST at beat %0d, expected %0d beats (start=%08h)",
                       wb_seq_beat_count, wb_seq_expected_beats, wb_seq_expected_addr);
              errors = errors + 1;
            end
            wb_seq_active = 1'b0;
          end else begin
            if (o_wb_cti != 3'b010) begin
              $display("FAIL: non-final burst beat did not use INCR CTI at %0t", $time);
              errors = errors + 1;
            end
            if (wb_seq_beat_count >= wb_seq_expected_beats) begin
              $display("FAIL: burst omitted END_BURST on its final expected beat at %0t", $time);
              errors = errors + 1;
            end
            wb_seq_expected_addr = wb_seq_expected_addr + 32'd4;
          end
        end else begin
          wb_classic_beats = wb_classic_beats + 1;
          if (wb_seq_beat_count != 1) begin
            $display("FAIL: CLASSIC transfer acknowledged more than one beat");
            errors = errors + 1;
          end
          wb_seq_active = 1'b0;
        end
      end else if (i_wb_err) begin
        if (wb_seq_beat_count >= wb_seq_expected_beats) begin
          $display("FAIL: Wishbone error occurred after all expected beats were already acknowledged");
          errors = errors + 1;
        end
        wb_seq_active = 1'b0;
      end
    end else if (wb_seq_active) begin

      $display("FAIL: Wishbone cycle dropped before terminating beat at %0t", $time);
      errors = errors + 1;
      wb_seq_active = 1'b0;
    end
  end
end

always @(posedge i_clk) begin
  if (i_rst_n && (dut.flush_state != FLUSH_STATE_IDLE) && dut.req_write_through_err) begin
    $display("FAIL: write-through error was classified while flush FSM active at %0t", $time);
    errors = errors + 1;
  end
end

always @(posedge i_clk) begin
  if (!i_rst_n) begin
end else begin
    if ((dut.req_state == REQ_STATE_STALL) && dut.flush_pending &&
        (dut.flush_state != FLUSH_STATE_IDLE))
      req_stall_flush_cycles = req_stall_flush_cycles + 1;
    if ((dut.req_state == REQ_STATE_BYPASS_TRANSFER) &&
        (dut.flush_state != FLUSH_STATE_IDLE))
      req_bypass_flush_cycles = req_bypass_flush_cycles + 1;
    if ((dut.req_state == REQ_STATE_STALL) && dut.flush_pending &&
        !dut.req_addr_tag[31] && dut.conf_cache_on &&
        (dut.conf_write_policy == CONF_WRITE_BACK))
      req_cacheable_stall_flush_cycles = req_cacheable_stall_flush_cycles + 1;
    if ((dut.req_state == REQ_STATE_BYPASS_TRANSFER) && dut.flush_pending &&
        !dut.req_addr_tag[31] && dut.conf_cache_on &&
        (dut.conf_write_policy == CONF_WRITE_BACK))
      req_cacheable_bypass_flush_cycles = req_cacheable_bypass_flush_cycles + 1;
  end
end

integer data_we_count;
integer meta_we_count;
reg meta_write_context_legal;
always @(posedge i_clk) begin
  if (i_rst_n) begin
    data_we_count = 0;
    meta_we_count = 0;
    meta_write_context_legal =
        ((dut.req_state == REQ_STATE_CACHE) && dut.req_we && dut.req_hit) ||
        ((dut.req_state == REQ_STATE_REFILL) && i_wb_ack);
    for (side_effect_i = 0; side_effect_i < 4; side_effect_i = side_effect_i + 1) begin
      if (dut.data_update_we[side_effect_i] === 1'b1)
        data_we_count = data_we_count + 1;
      if (dut.meta_update_we[side_effect_i] === 1'b1)
        meta_we_count = meta_we_count + 1;
    end
    if (data_we_count > 1) begin
      $display("FAIL: more than one data bank written in one cycle at %0t", $time);
      errors = errors + 1;
    end
    if ((data_we_count != 0) && !meta_write_context_legal) begin
      $display("FAIL: data RAM write in an unexpected FSM context at %0t req=%h flush=%h",
               $time, dut.req_state, dut.flush_state);
      errors = errors + 1;
    end
    if (meta_we_count != 0) begin
      if (!(((dut.req_state == REQ_STATE_CACHE) && dut.req_hit && dut.req_we &&
             !dut.lookup_dirty[dut.mem_id] && !dut.req_write_through) ||
            ((dut.req_state == REQ_STATE_LOOKUP) &&
             ((dut.conf_associativity == CONF_2_WAY_SET) ||
              (dut.conf_associativity == CONF_4_WAY_SET))) ||
            (dut.req_state == REQ_STATE_UPDATE_META) ||
            ((dut.req_state == REQ_STATE_BUS_ERR) &&
             (dut.req_write_through_err || dut.req_refill_err)) ||
            ((dut.flush_state == FLUSH_STATE_LOOKUP) && !dut.flush_line_dirty) ||
            (dut.flush_state == FLUSH_STATE_UPDATE_META))) begin
        $display("FAIL: metadata RAM write in an unexpected FSM context at %0t req=%h flush=%h",
                 $time, dut.req_state, dut.flush_state);
        errors = errors + 1;
      end
      if (meta_we_count > 1 &&
          !((dut.flush_state == FLUSH_STATE_LOOKUP) && !dut.flush_line_dirty)) begin
        $display("FAIL: multiple metadata banks written outside clean-line invalidation at %0t",
                 $time);
        errors = errors + 1;
      end
    end
  end
end

// directed pipeline tests
task pipelined_cache_hit_to_bypass;
  input [31:0] cache_addr;
  input [31:0] bypass_addr;
  reg [31:0] got_cache;
  reg [31:0] got_bypass;
  integer timeout;
  begin
    expect_read(cache_addr, 3'b010);
    @(negedge i_clk);
    while (dut.req_state !== REQ_STATE_ADDR) @(negedge i_clk);
    i_ahb5_addr = cache_addr;
    i_ahb5_we = 1'b0;
    i_ahb5_size = 3'b010;
    i_ahb5_trans = 2'b10;
    @(posedge i_clk);
    #1 i_ahb5_trans = 2'b00;
    @(negedge i_clk);
    got_cache = o_ahb5_rdata;
    if ((o_ahb5_ready !== 1'b1) ||
        (got_cache !== expected_read_word(cache_addr, 3'b010))) begin
      $display("FAIL: CACHE->BYPASS setup hit was not ready/correct"); errors = errors + 1;
    end
    i_ahb5_addr = bypass_addr;
    i_ahb5_we = 1'b0;
    i_ahb5_size = 3'b010;
    i_ahb5_trans = 2'b10;
    @(posedge i_clk);
    #1 i_ahb5_trans = 2'b00;
    timeout = 0;
    while ((dut.req_state !== REQ_STATE_BYPASS_RESPONSE) && (timeout < MAX_WAIT)) begin
      @(negedge i_clk); timeout = timeout + 1;
    end
    if (timeout >= MAX_WAIT) begin
      $display("FAIL: timeout in CACHE->BYPASS pipeline test"); errors = errors + 1;
    end else begin
      got_bypass = o_ahb5_rdata;
      if ((o_ahb5_ready !== 1'b1) ||
          (got_bypass !== expected_read_word(bypass_addr, 3'b010))) begin
        $display("FAIL: bypass data after CACHE->BYPASS got=%08h expected=%08h",
                 got_bypass, expected_read_word(bypass_addr, 3'b010)); errors = errors + 1;
      end
      @(posedge i_clk); #1;
      tests_run = tests_run + 1;
    end
    i_ahb5_trans = 2'b00;
    i_ahb5_we = 1'b0;
  end
endtask

task pipelined_cache_to_stall_on_config_change;
  input [31:0] first_addr;
  input [31:0] second_addr;
  input [31:0] third_addr;
  reg [31:0] first_data;
  reg [31:0] second_data;
  reg [31:0] third_data;
  integer timeout;
  begin

    expect_read(first_addr, 3'b010);
    expect_read(second_addr, 3'b010);
    expect_read(third_addr, 3'b010);
    @(negedge i_clk);
    while (dut.req_state !== REQ_STATE_ADDR) @(negedge i_clk);
    i_ahb5_addr = first_addr;
    i_ahb5_we = 1'b0;
    i_ahb5_size = 3'b010;
    i_ahb5_trans = 2'b10;
    @(posedge i_clk); #1;

    @(negedge i_clk);
    first_data = o_ahb5_rdata;
    if ((o_ahb5_ready !== 1'b1) ||
        (first_data !== expected_read_word(first_addr, 3'b010))) begin
      $display("FAIL: first pipelined CACHE->STALL read mismatch"); errors = errors + 1;
    end
    i_ahb5_addr = second_addr;
    i_ahb5_we = 1'b0;
    i_ahb5_size = 3'b010;
    i_ahb5_trans = 2'b10;
    i_spr_cache_size = dut.conf_active[6:5];
    i_spr_associativity = dut.conf_active[4:3];
    i_spr_cache_line_size = dut.conf_active[2:1] ^ 2'b01;
    i_spr_write_policy = dut.conf_active[0];
    @(posedge i_clk); #1;

    @(negedge i_clk);
    second_data = o_ahb5_rdata;
    if ((o_ahb5_ready !== 1'b1) ||
        (second_data !== expected_read_word(second_addr, 3'b010))) begin
      $display("FAIL: second pipelined CACHE->STALL read mismatch"); errors = errors + 1;
    end
    i_ahb5_addr = third_addr;
    i_ahb5_we = 1'b0;
    i_ahb5_size = 3'b010;
    i_ahb5_trans = 2'b10;
    @(posedge i_clk); #1 i_ahb5_trans = 2'b00;
    if (dut.req_state !== REQ_STATE_STALL) begin
      $display("FAIL: expected CACHE->STALL on config change, state=%h", dut.req_state);
      errors = errors + 1;
    end

    if (first_data !== expected_read_word(first_addr, 3'b010)) begin
      $display("FAIL: pipelined first cache data mismatch got=%08h expected=%08h",
               first_data, expected_read_word(first_addr, 3'b010)); errors = errors + 1;
    end
    if (second_data !== expected_read_word(second_addr, 3'b010)) begin
      $display("FAIL: pipelined second cache data mismatch got=%08h expected=%08h",
               second_data, expected_read_word(second_addr, 3'b010)); errors = errors + 1;
    end

    timeout = 0;
    while (!((dut.req_state == REQ_STATE_CACHE) && dut.req_hit && o_ahb5_ready) &&
           (timeout < MAX_WAIT)) begin
      @(negedge i_clk); #1; timeout = timeout + 1;
    end
    if (timeout >= MAX_WAIT) begin
      $display("FAIL: stalled third request did not resume after flush"); errors = errors + 1;
    end else begin
      third_data = o_ahb5_rdata;
      if (third_data !== expected_read_word(third_addr, 3'b010)) begin
        $display("FAIL: resumed third request data mismatch got=%08h expected=%08h",
                 third_data, expected_read_word(third_addr, 3'b010)); errors = errors + 1;
      end
      @(posedge i_clk); #1;
      tests_run = tests_run + 3;
    end
    i_ahb5_trans = 2'b00;
    wait_cache_idle();
  end
endtask

task pipelined_bypass_response_to_stall;
  input [31:0] bypass_addr;
  input [31:0] cache_addr;
  reg [31:0] bypass_data;
  reg [31:0] cache_data;
  integer timeout;
  begin

    expect_read(cache_addr, 3'b010);

    wb_wait_cfg = 2;
    @(negedge i_clk);
    while (dut.req_state !== REQ_STATE_ADDR) @(negedge i_clk);
    i_ahb5_addr = bypass_addr;
    i_ahb5_we = 1'b0;
    i_ahb5_size = 3'b010;
    i_ahb5_trans = 2'b10;
    @(posedge i_clk); #1 i_ahb5_trans = 2'b00;

    timeout = 0;
    while ((dut.req_state !== REQ_STATE_BYPASS_TRANSFER) && (timeout < MAX_WAIT)) begin
      @(negedge i_clk); timeout = timeout + 1;
    end
    if (timeout >= MAX_WAIT) begin
      $display("FAIL: did not enter bypass transfer for BYPASS_RESPONSE->STALL test");
      errors = errors + 1;
    end else begin
      @(negedge i_clk);
      i_spr_cache_size = dut.conf_active[6:5];
      i_spr_associativity = dut.conf_active[4:3];
      i_spr_cache_line_size = dut.conf_active[2:1] ^ 2'b01;
      i_spr_write_policy = dut.conf_active[0];
      timeout = 0;
      while ((dut.req_state !== REQ_STATE_BYPASS_RESPONSE) && (timeout < MAX_WAIT)) begin
        @(negedge i_clk); timeout = timeout + 1;
      end
      if (timeout >= MAX_WAIT) begin
        $display("FAIL: bypass did not reach response state before stall test");
        errors = errors + 1;
      end else begin
        bypass_data = o_ahb5_rdata;
        if ((o_ahb5_ready !== 1'b1) ||
            (bypass_data !== expected_read_word(bypass_addr, 3'b010))) begin
          $display("FAIL: bypass response data mismatch before STALL"); errors = errors + 1;
        end
        i_ahb5_addr = cache_addr;
        i_ahb5_we = 1'b0;
        i_ahb5_size = 3'b010;
        i_ahb5_trans = 2'b10;
        @(posedge i_clk); #1 i_ahb5_trans = 2'b00;
        if (dut.req_state !== REQ_STATE_STALL) begin
          $display("FAIL: expected BYPASS_RESPONSE->STALL, state=%h", dut.req_state);
          errors = errors + 1;
        end
        timeout = 0;
        while (!((dut.req_state == REQ_STATE_CACHE) && dut.req_hit && o_ahb5_ready) &&
               (timeout < MAX_WAIT)) begin
          @(negedge i_clk); #1; timeout = timeout + 1;
        end
        if (timeout >= MAX_WAIT) begin
          $display("FAIL: request did not resume after BYPASS_RESPONSE->STALL"); errors = errors + 1;
        end else begin
          cache_data = o_ahb5_rdata;
          if (cache_data !== expected_read_word(cache_addr, 3'b010)) begin
            $display("FAIL: cache data after BYPASS_RESPONSE->STALL mismatch"); errors = errors + 1;
          end
          @(posedge i_clk); #1;
          tests_run = tests_run + 2;
        end
      end
    end
    i_ahb5_trans = 2'b00;
    wait_cache_idle();
    wb_wait_cfg = 0;
  end
endtask

// randomized wishbone tests
task enable_random_wb_waits;
  input integer max_wait;
  begin
    wb_wait_cfg = 0;
    wb_random_wait_max = max_wait;
    wb_random_wait_enable = 1;
    $display("INFO: randomized Wishbone ACK delay enabled (0..%0d cycles)", max_wait);
  end
endtask

task disable_random_wb_waits;
  begin
    wb_random_wait_enable = 0;
    wb_wait_cfg = 0;
  end
endtask

task randomized_wishbone_campaign;
  integer hist_i;
  integer before_errs;
  integer writes_before_bypass;
  begin
    wait_cache_idle();
    set_config(2'b00, CONF_DIRECT_MAP, 2'b00, CONF_WRITE_BACK);
    enable_random_wb_waits(5);
    before_errs = wb_error_beats;

    expect_read(32'h0000_A000, 3'b010);
    expect_read(32'h0000_A010, 3'b010);
    expect_read(32'h0000_A020, 3'b010);
    expect_write(32'h0000_A000, 3'b010, 32'hA100_0001);
    expect_write(32'h0000_A010, 3'b010, 32'hA100_0002);
    expect_write(32'h0000_A020, 3'b010, 32'hA100_0003);

    arm_bus_error(2);
    expect_error_read(32'h0000_B030, 3'b010);
    expect_read(32'h0000_B030, 3'b010);

    expect_write(32'h0000_C000, 3'b010, 32'hC000_1111);
    arm_bus_error(2);
    expect_error_read(32'h0000_C400, 3'b010);
    expect_read(32'h0000_C000, 3'b010);
    expect_read(32'h0000_C400, 3'b010);

    writes_before_bypass = wb_writes;
    arm_bus_error(0);
    expect_error_write(32'h8000_5000, 3'b010, 32'hBAD0_5000);
    if (wb_writes != writes_before_bypass) begin
      $display("FAIL: errored bypass WRITE was incorrectly ACKed/written to memory");
      errors = errors + 1;
    end
    expect_read(32'h8000_5000, 3'b010);
    writes_before_bypass = wb_writes;
    expect_write(32'h8000_5004, 3'b010, 32'h600D_5004);
    if (wb_writes != (writes_before_bypass + 1)) begin
      $display("FAIL: successful bypass WRITE did not produce exactly one Wishbone write ACK");
      errors = errors + 1;
    end
    expect_read(32'h8000_5004, 3'b010);

    expect_write(32'h0000_D000, 3'b010, 32'hD000_0001);
    expect_write(32'h0000_D010, 3'b010, 32'hD000_0002);
    arm_bus_error(2);
    set_config(2'b00, CONF_DIRECT_MAP, 2'b00, CONF_WRITE_THROUGH);
    if (wb_error_beats != (before_errs + 4)) begin
      $display("FAIL: randomized Wishbone campaign expected exactly four injected errors; observed %0d",
               wb_error_beats - before_errs);
      errors = errors + 1;
    end
    if (err_armed) begin
      $display("FAIL: programmed Wishbone error remained armed after randomized campaign");
      errors = errors + 1;
    end

    if (wb_random_beats < 40) begin
      $display("FAIL: too few Wishbone beats used randomized waits: %0d", wb_random_beats);
      errors = errors + 1;
    end
    for (hist_i = 0; hist_i <= 5; hist_i = hist_i + 1) begin
      if (wb_random_wait_hist[hist_i] == 0) begin
        $display("FAIL: randomized Wishbone wait bin %0d was not exercised", hist_i);
        errors = errors + 1;
      end
    end
    disable_random_wb_waits();
    wait_cache_idle();
    $display("PASS: randomized Wishbone waits, refill/evict/flush errors, bypass write error");
  end
endtask

// concurrency tests
task concurrent_uncached_write_during_dirty_flush;
  reg [31:0] result_data;
  reg result_err;
  integer result_resp_cycles;
  integer timeout;
  integer stall_before;
  integer bypass_before;
  reg [31:0] uncached_addr;
  begin
    wait_cache_idle();
    set_config(2'b00, CONF_DIRECT_MAP, 2'b00, CONF_WRITE_BACK);

    expect_write(32'h0000_E000, 3'b010, 32'hE000_0001);
    expect_write(32'h0000_E010, 3'b010, 32'hE000_0002);
    expect_write(32'h0000_E020, 3'b010, 32'hE000_0003);

    enable_random_wb_waits(5);
    stall_before = req_stall_flush_cycles;
    bypass_before = req_bypass_flush_cycles;
    uncached_addr = 32'h8000_5200;

    @(negedge i_clk);
    i_spr_cache_size = 2'b01;
    i_spr_associativity = CONF_DIRECT_MAP;
    i_spr_cache_line_size = 2'b01;
    i_spr_write_policy = CONF_WRITE_BACK;

    timeout = 0;
    while (!((dut.flush_state == FLUSH_STATE_WRITEBACK) &&
             (dut.req_state == REQ_STATE_ADDR)) && (timeout < MAX_WAIT)) begin
      @(negedge i_clk);
      timeout = timeout + 1;
    end
    if (timeout >= MAX_WAIT) begin
      $display("FAIL: concurrency test did not reach flush WRITEBACK with request FSM at ADDR");
      errors = errors + 1;
    end else begin

      ahb_transfer(1'b1, uncached_addr, 3'b010, 32'h5252_AAAA,
                   result_data, result_err, result_resp_cycles);
      if (result_err) begin
        $display("FAIL: uncacheable write during flush returned an AHB error");
        errors = errors + 1;
      end
    end

    wait_cache_idle();
    if ((req_stall_flush_cycles - stall_before) == 0) begin
      $display("FAIL: uncacheable request did not actually stall behind flush writeback");
      errors = errors + 1;
    end
    if ((req_bypass_flush_cycles - bypass_before) == 0) begin
      $display("FAIL: uncacheable bypass did not overlap the still-active flush");
      errors = errors + 1;
    end
    if (wb_mem[mem_index(uncached_addr)] !== ref_mem[mem_index(uncached_addr)]) begin
      $display("FAIL: uncacheable write during flush not reflected in backing memory");
      errors = errors + 1;
    end
    expect_read(uncached_addr, 3'b010);
    disable_random_wb_waits();
    $display("PASS: uncacheable write safely stalls/resumes during dirty flush");
  end
endtask

task concurrent_cacheable_request_during_dirty_flush;
  reg [31:0] result_data;
  reg result_err;
  integer result_resp_cycles;
  integer timeout;
  integer stall_before;
  integer illegal_bypass_before;
  reg [31:0] cacheable_addr;
  begin
    wait_cache_idle();
    set_config(2'b00, CONF_DIRECT_MAP, 2'b00, CONF_WRITE_BACK);
    expect_write(32'h0000_E400, 3'b010, 32'hE400_0001);
    expect_write(32'h0000_E410, 3'b010, 32'hE400_0002);
    expect_write(32'h0000_E420, 3'b010, 32'hE400_0003);

    enable_random_wb_waits(4);
    stall_before = req_cacheable_stall_flush_cycles;
    illegal_bypass_before = req_cacheable_bypass_flush_cycles;
    cacheable_addr = 32'h0000_E800;

    @(negedge i_clk);
    i_spr_cache_size = 2'b00;
    i_spr_associativity = CONF_2_WAY_SET;
    i_spr_cache_line_size = 2'b01;
    i_spr_write_policy = CONF_WRITE_BACK;

    timeout = 0;
    while (!((dut.flush_state == FLUSH_STATE_WRITEBACK) &&
             (dut.req_state == REQ_STATE_ADDR)) && (timeout < MAX_WAIT)) begin
      @(negedge i_clk);
      timeout = timeout + 1;
    end
    if (timeout >= MAX_WAIT) begin
      $display("FAIL: cacheable concurrency test did not reach dirty flush WRITEBACK");
      errors = errors + 1;
    end else begin

      ahb_transfer(1'b0, cacheable_addr, 3'b010, 32'h0,
                   result_data, result_err, result_resp_cycles);
      if (result_err || (result_data !== expected_read_word(cacheable_addr, 3'b010))) begin
        $display("FAIL: cacheable request did not resume correctly after dirty flush");
        errors = errors + 1;
      end
    end

    wait_cache_idle();
    if ((req_cacheable_stall_flush_cycles - stall_before) == 0) begin
      $display("FAIL: cacheable request was not observed stalled during flush_pending");
      errors = errors + 1;
    end
    if ((req_cacheable_bypass_flush_cycles - illegal_bypass_before) != 0) begin
      $display("FAIL: cacheable write-back request incorrectly entered BYPASS_TRANSFER during flush_pending");
      errors = errors + 1;
    end
    disable_random_wb_waits();
    $display("PASS: cacheable request remains stalled until dirty flush completes");
  end
endtask

task concurrent_configuration_changes_during_flush;
  integer timeout;
  reg [6:0] original_conf;
  reg [6:0] final_conf;
  begin
    wait_cache_idle();
    set_config(2'b00, CONF_DIRECT_MAP, 2'b00, CONF_WRITE_BACK);
    expect_write(32'h0000_EC00, 3'b010, 32'hEC00_0001);
    expect_write(32'h0000_EC10, 3'b010, 32'hEC00_0002);
    expect_write(32'h0000_EC20, 3'b010, 32'hEC00_0003);
    original_conf = dut.conf_active;
    final_conf = {2'b10, CONF_4_WAY_SET, 2'b10, CONF_WRITE_THROUGH};

    enable_random_wb_waits(5);
    @(negedge i_clk);

    i_spr_cache_size = 2'b01;
    i_spr_associativity = CONF_2_WAY_SET;
    i_spr_cache_line_size = 2'b01;
    i_spr_write_policy = CONF_WRITE_BACK;

    timeout = 0;
    while ((dut.flush_state != FLUSH_STATE_WRITEBACK) && (timeout < MAX_WAIT)) begin
      @(negedge i_clk);
      timeout = timeout + 1;
    end
    if (timeout >= MAX_WAIT) begin
      $display("FAIL: configuration-race test did not reach flush WRITEBACK");
      errors = errors + 1;
    end else begin

      @(negedge i_clk);
      i_spr_cache_size = 2'b10;
      i_spr_associativity = CONF_4_WAY_SET;
      i_spr_cache_line_size = 2'b10;
      i_spr_write_policy = CONF_WRITE_THROUGH;
      @(posedge i_clk);
      #1;
      if (dut.conf_active !== original_conf) begin
        $display("FAIL: conf_active changed before the in-progress flush completed: old=%b now=%b",
                 original_conf, dut.conf_active);
        errors = errors + 1;
      end
    end

    set_config(2'b10, CONF_4_WAY_SET, 2'b10, CONF_WRITE_THROUGH);
    if (dut.conf_active !== final_conf) begin
      $display("FAIL: configuration race did not commit latest SPR configuration expected=%b got=%b",
               final_conf, dut.conf_active);
      errors = errors + 1;
    end
    disable_random_wb_waits();
    expect_write(32'h0000_ED00, 3'b010, 32'hED00_1234);
    expect_read(32'h0000_ED00, 3'b010);
    wait_cache_idle();
    $display("PASS: multiple SPR changes during flush commit only latest configuration");
  end
endtask

// test sequence
reg [31:0] rd;
reg err;
integer resp_n;
integer before_reads;
integer before_writes;
integer n;
integer s;
integer asso;
integer linec;
integer pol;
integer rv;
integer cfg_index;
reg [31:0] base_addr;
reg [31:0] stride;
reg [31:0] addrs [0:4];
reg [31:0] data_value;

initial begin
  errors = 0;
  tests_run = 0;
  wb_reads = 0;
  wb_writes = 0;
  wb_ack_count = 0;
  wb_wait_cfg = 0;
  wb_wait_count = 0;
  wb_target_wait = 0;
  wb_random_wait_enable = 0;
  wb_random_wait_max = 0;
  wb_prng_state = 32'h1BAD_F00D;
  wb_beat_seen = 1'b0;
  wb_model_addr = 32'b0;
  wb_model_wdata = 32'b0;
  wb_model_sel = 4'b0;
  wb_model_we = 1'b0;
  wb_model_cti = 3'b0;
  wb_random_beats = 0;
  wb_random_wait_cycles = 0;
  wb_error_beats = 0;
  req_stall_flush_cycles = 0;
  req_bypass_flush_cycles = 0;
  req_cacheable_stall_flush_cycles = 0;
  req_cacheable_bypass_flush_cycles = 0;
  for (n = 0; n < 8; n = n + 1) wb_random_wait_hist[n] = 0;
  err_countdown = 0;
  err_armed = 1'b0;
  touched_count = 0;
  i_rst_n = 1'b0;

  i_ahb5_addr = 32'h0;
  i_ahb5_we = 1'b0;
  i_ahb5_trans = 2'b00;
  i_ahb5_size = 3'b010;
  i_ahb5_wdata = 32'h0;

  i_spr_cache_size = 2'b11;
  i_spr_associativity = CONF_DIRECT_MAP;
  i_spr_cache_line_size = 2'b00;
  i_spr_write_policy = CONF_WRITE_THROUGH;

  for (n = 0; n < MAX_WORDS; n = n + 1) begin
    wb_mem[n] = 32'h6D2B79F5 ^ (n * 32'h10204081);
    ref_mem[n] = wb_mem[n];
    touched[n] = 1'b0;
  end

  for (n = 0; n < 6; n = n + 1) @(posedge i_clk);
  #1 i_rst_n = 1'b1;

  $display("\n============================================================");
  $display(" data_cache self-checking testbench begins");
  $display("============================================================\n");

  wait_cache_idle();
  $display("PASS: initial reset flush completed");

  set_config(2'b00, CONF_DIRECT_MAP, 2'b00, CONF_WRITE_BACK);
  $display("PASS: selected 1KB/direct/16B/write-back configuration");

  base_addr = 32'h0000_0100;
  expect_read(base_addr, 3'b010);
  before_reads = wb_reads;
  expect_read(base_addr, 3'b010);
  if (wb_reads != before_reads) begin
    $display("FAIL: cache hit generated Wishbone reads");
    errors = errors + 1;
  end
  expect_write(base_addr, 3'b010, 32'hA1B2_C3D4);
  expect_read(base_addr, 3'b010);
  expect_write(base_addr + 0, 3'b000, 32'h0000_005A);
  expect_read(base_addr + 0, 3'b000);
  expect_write(base_addr + 1, 3'b000, 32'h0000_5A00);
  expect_read(base_addr + 1, 3'b000);
  expect_write(base_addr + 2, 3'b000, 32'h005A_0000);
  expect_read(base_addr + 2, 3'b000);
  expect_write(base_addr + 3, 3'b000, 32'h5A00_0000);
  expect_read(base_addr + 3, 3'b000);
  expect_write(base_addr + 0, 3'b001, 32'h0000_BEEF);
  expect_read(base_addr + 0, 3'b001);
  expect_write(base_addr + 2, 3'b001, 32'hBEEF_0000);
  expect_read(base_addr + 2, 3'b001);
  $display("PASS: direct-mapped refill/hit/word/byte/halfword tests");

  pipelined_cached_reads(32'h0000_0100, 32'h0000_0120);
  pipelined_bypass_to_cache(32'h8000_0240, 32'h0000_0100);
  pipelined_bypass_reads(32'h8000_0250, 32'h8000_0260);
  pipelined_cache_hit_to_bypass(32'h0000_0100, 32'h8000_0270);
  $display("PASS: pipelined CACHE/BYPASS_RESPONSE transitions");

  pipelined_cache_to_stall_on_config_change(32'h0000_0100,
                                             32'h0000_0120,
                                             32'h0000_0140);

  set_config(2'b00, CONF_DIRECT_MAP, 2'b00, CONF_WRITE_BACK);
  pipelined_bypass_response_to_stall(32'h8000_0278, 32'h0000_0160);
  set_config(2'b00, CONF_DIRECT_MAP, 2'b00, CONF_WRITE_BACK);

  stride = 32'd1024;
  expect_write(base_addr, 3'b010, 32'h1122_3344);
  before_writes = wb_writes;
  expect_write(base_addr + stride, 3'b010, 32'h5566_7788);
  if (wb_writes < (before_writes + 4)) begin
    $display("FAIL: expected a four-word dirty victim writeback");
    errors = errors + 1;
  end
  expect_read(base_addr, 3'b010);
  expect_read(base_addr + stride, 3'b010);
  $display("PASS: dirty direct-mapped eviction and refill");

  expect_write(32'h8000_0200, 3'b010, 32'hCAFE_BABE);
  expect_read(32'h8000_0200, 3'b010);
  $display("PASS: uncacheable bypass read/write");

  set_config(2'b00, CONF_DIRECT_MAP, 2'b00, CONF_WRITE_THROUGH);
  before_reads = wb_reads;
  before_writes = wb_writes;
  expect_write(32'h0000_1800, 3'b010, 32'hDEAD_1234);
  if (wb_writes != before_writes + 1) begin
    $display("FAIL: write-through miss did not issue exactly one memory write");
    errors = errors + 1;
  end
  expect_read(32'h0000_1800, 3'b010);
  if (wb_reads < before_reads + 4) begin
    $display("FAIL: write-through miss unexpectedly allocated the line");
    errors = errors + 1;
  end
  $display("PASS: write-through/no-write-allocate behavior");

  expect_read(32'h0000_1800, 3'b010);
  arm_bus_error(0);
  expect_error_write(32'h0000_1800, 3'b010, 32'hBAD0_0001);
  expect_read(32'h0000_1800, 3'b010);
  $display("PASS: write-through hit error invalidation and AHB response");

  arm_bus_error(0);
  expect_error_read(32'h8000_0300, 3'b010);
  expect_read(32'h8000_0300, 3'b010);
  $display("PASS: bypass read error and recovery");

  set_config(2'b00, CONF_DIRECT_MAP, 2'b00, CONF_WRITE_BACK);
  arm_bus_error(1);
  expect_error_read(32'h0000_2800, 3'b010);
  expect_read(32'h0000_2800, 3'b010);
  $display("PASS: partial refill error invalidation and recovery");

  expect_write(32'h0000_0400, 3'b010, 32'hFACE_1001);
  arm_bus_error(1);
  expect_error_read(32'h0000_0800, 3'b010);
  expect_read(32'h0000_0400, 3'b010);
  expect_read(32'h0000_0800, 3'b010);
  $display("PASS: dirty eviction error preserves victim");

  expect_write(32'h0000_0C00, 3'b010, 32'h0BAD_F00D);
  arm_bus_error(1);
  set_config(2'b00, CONF_DIRECT_MAP, 2'b00, CONF_WRITE_THROUGH);
  if (wb_mem[32'h0000_0C00 >> 2] !== ref_mem[32'h0000_0C00 >> 2]) begin
    $display("FAIL: flush retry did not preserve/write back dirty data");
    errors = errors + 1;
  end
  $display("PASS: flush writeback error retry");

  set_config(2'b00, CONF_2_WAY_SET, 2'b00, CONF_WRITE_BACK);
  stride = 32'd512;
  addrs[0] = 32'h0000_4000;
  addrs[1] = addrs[0] + stride;
  addrs[2] = addrs[1] + stride;
  expect_write(addrs[0], 3'b010, 32'h2000_0001);
  expect_write(addrs[1], 3'b010, 32'h2000_0002);
  expect_write(addrs[2], 3'b010, 32'h2000_0003);
  expect_read(addrs[0], 3'b010);
  expect_read(addrs[1], 3'b010);
  expect_read(addrs[2], 3'b010);
  $display("PASS: two-way set conflicts/replacement/data integrity");

  set_config(2'b00, CONF_4_WAY_SET, 2'b00, CONF_WRITE_BACK);
  stride = 32'd256;
  addrs[0] = 32'h0000_5000;
  addrs[1] = addrs[0] + stride;
  addrs[2] = addrs[1] + stride;
  addrs[3] = addrs[2] + stride;
  addrs[4] = addrs[3] + stride;
  expect_write(addrs[0], 3'b010, 32'h4000_0001);
  expect_write(addrs[1], 3'b010, 32'h4000_0002);
  expect_write(addrs[2], 3'b010, 32'h4000_0003);
  expect_write(addrs[3], 3'b010, 32'h4000_0004);
  expect_write(addrs[4], 3'b010, 32'h4000_0005);
  expect_read(addrs[0], 3'b010);
  expect_read(addrs[1], 3'b010);
  expect_read(addrs[2], 3'b010);
  expect_read(addrs[3], 3'b010);
  expect_read(addrs[4], 3'b010);
  $display("PASS: four-way set conflicts/replacement/data integrity");

  @(negedge i_clk);
  i_spr_cache_size = 2'b00;
  i_spr_associativity = CONF_DIRECT_MAP;
  i_spr_cache_line_size = 2'b01;
  i_spr_write_policy = CONF_WRITE_BACK;
  @(posedge i_clk);
  #1;

  n = 0;
  while ((dut.flush_pending !== 1'b1) && (n < 20)) begin
    @(negedge i_clk);
    n = n + 1;
  end
  if (dut.flush_pending !== 1'b1) begin
    $display("FAIL: configuration change did not assert flush_pending");
    errors = errors + 1;
  end
  ahb_transfer(1'b0, 32'h0000_6000, 3'b010, 32'h0, rd, err, resp_n);
  if (err || (rd !== expected_read_word(32'h0000_6000, 3'b010))) begin
    $display("FAIL: cacheable request did not resume correctly after flush");
    errors = errors + 1;
  end
  wait_cache_idle();
  $display("PASS: request stall/resume across configuration flush");

  expect_write(32'h0000_6200, 3'b010, 32'h7654_3210);
  @(negedge i_clk);
  i_spr_cache_size = 2'b00;
  i_spr_associativity = CONF_OFF;
  i_spr_cache_line_size = 2'b00;
  i_spr_write_policy = CONF_WRITE_BACK;
  @(posedge i_clk);
  #1;
  n = 0;
  while ((dut.flush_pending !== 1'b1) && (n < 20)) begin
    @(negedge i_clk);
    n = n + 1;
  end
  if (dut.flush_pending !== 1'b1) begin
    $display("FAIL: disabling cache did not request a flush");
    errors = errors + 1;
  end
  ahb_transfer(1'b0, 32'h0000_6300, 3'b010, 32'h0, rd, err, resp_n);
  if (err || (rd !== expected_read_word(32'h0000_6300, 3'b010))) begin
    $display("FAIL: stalled request did not bypass correctly after cache disable");
    errors = errors + 1;
  end
  wait_cache_idle();
  $display("PASS: STALL hold and STALL->BYPASS_TRANSFER after cache disable");

  wb_wait_cfg = 2;
  expect_read(32'h0000_7000, 3'b010);
  expect_write(32'h8000_7100, 3'b010, 32'h1234_5678);
  expect_read(32'h8000_7100, 3'b010);
  wb_wait_cfg = 0;
  $display("PASS: Wishbone wait-state handling");

  randomized_wishbone_campaign();

  cfg_index = 0;
  for (s = 0; s < 4; s = s + 1) begin
    for (asso = 0; asso < 4; asso = asso + 1) begin
      for (linec = 0; linec < 4; linec = linec + 1) begin
        for (pol = 0; pol < 2; pol = pol + 1) begin
          set_config(s[1:0], asso[1:0], linec[1:0], pol[0]);
          base_addr = 32'h0001_0000 + (cfg_index * 32'h0000_0100);
          data_value = 32'h9000_0000 ^ cfg_index;
          expect_write(base_addr, 3'b010, data_value);
          expect_read(base_addr, 3'b010);
          cfg_index = cfg_index + 1;
        end
      end
    end
  end
  $display("PASS: all 128 configurations received write/read smoke coverage");

  concurrent_uncached_write_during_dirty_flush();
  concurrent_cacheable_request_during_dirty_flush();
  concurrent_configuration_changes_during_flush();

  set_config(2'b01, CONF_2_WAY_SET, 2'b01, CONF_WRITE_BACK);
  for (n = 0; n < 250; n = n + 1) begin
    rv = $random;
    base_addr = 32'h0001_8000 + ((rv & 16'h01FF) << 2);
    case ((rv >> 9) & 3)
      0: begin
        base_addr[1:0] = rv[11:10];
        if (rv[12]) begin
          data_value = $random;
          expect_write(base_addr, 3'b000, data_value);
        end else begin
          expect_read(base_addr, 3'b000);
        end
      end
      1: begin
        base_addr[1:0] = rv[12] ? 2'b10 : 2'b00;
        if (rv[13]) begin
          data_value = $random;
          expect_write(base_addr, 3'b001, data_value);
        end else begin
          expect_read(base_addr, 3'b001);
        end
      end
      default: begin
        base_addr[1:0] = 2'b00;
        if (rv[14]) begin
          data_value = $random;
          expect_write(base_addr, 3'b010, data_value);
        end else begin
          expect_read(base_addr, 3'b010);
        end
      end
    endcase
  end
  $display("PASS: 250 randomized mixed AHB transactions");

  set_config(2'b00, CONF_OFF, 2'b00, CONF_WRITE_BACK);
  wait_cache_idle();
  compare_all_backing();
  if (err_armed) begin
    $display("FAIL: a programmed Wishbone error was never consumed");
    errors = errors + 1;
  end
  if (wb_random_beats < 40) begin
    $display("FAIL: randomized Wishbone campaign did not reach minimum beat coverage");
    errors = errors + 1;
  end
  if (req_cacheable_bypass_flush_cycles != 0) begin
    $display("FAIL: cacheable write-back traffic bypassed while flush_pending was active");
    errors = errors + 1;
  end

  $display("\n---------------- FSM STATE COVERAGE ----------------");
  for (n = 0; n < 12; n = n + 1)
    $display("REQ state %0h visited %0d cycles", n, req_state_cycles[n]);
  for (n = 0; n < 8; n = n + 1)
    if(n != 1 | n != 2 | n != 3)
      $display("FLUSH state %0h visited %0d cycles", n, flush_state_cycles[n]);

  $display("\n---------------- REQUEST BRANCH COVERAGE ----------------");
  for (n = 0; n < 32; n = n + 1) begin
    $display("REQ branch %0d : %0d", n, req_branch_count[n]);
    if (req_branch_count[n] == 0) begin
      $display("FAIL: required request-FSM branch %0d was never exercised", n);
      errors = errors + 1;
    end
  end
  $display("\n---------------- FLUSH BRANCH COVERAGE -----------------");
  for (n = 0; n < 10; n = n + 1) begin
    $display("FLUSH branch %0d : %0d", n, flush_branch_count[n]);
    if (flush_branch_count[n] == 0) begin
      $display("FAIL: required flush-FSM branch %0d was never exercised", n);
      errors = errors + 1;
    end
  end

  $display("\n---------------- REQUEST TRANSITIONS ----------------");
  for (a = 0; a < 12; a = a + 1)
    for (b = 0; b < 12; b = b + 1)
      if (req_transition_count[a * 12 + b] != 0)
        $display("REQ %0h -> %0h : %0d", a, b, req_transition_count[a * 12 + b]);

  $display("\n---------------- FLUSH TRANSITIONS -----------------");
  for (a = 0; a < 8; a = a + 1)
    for (b = 0; b < 8; b = b + 1)
      if (flush_transition_count[a * 8 + b] != 0)
        $display("FLUSH %0h -> %0h : %0d", a, b, flush_transition_count[a * 8 + b]);

  $display("\n---------------- EXTENDED WISHBONE / CONCURRENCY METRICS ----------------");
  $display("Randomized Wishbone beats=%0d, randomized wait cycles=%0d, injected errors=%0d",
           wb_random_beats, wb_random_wait_cycles, wb_error_beats);
  for (n = 0; n <= 5; n = n + 1)
    $display("Randomized ACK wait %0d cycles : %0d beats", n, wb_random_wait_hist[n]);
  $display("STALL during flush=%0d cycles, BYPASS_TRANSFER overlapping flush=%0d cycles",
           req_stall_flush_cycles, req_bypass_flush_cycles);
  $display("Cacheable STALL during write-back flush=%0d cycles, forbidden cacheable bypass=%0d cycles",
           req_cacheable_stall_flush_cycles, req_cacheable_bypass_flush_cycles);

  $display("\nTransactions=%0d, Wishbone reads=%0d, Wishbone writes=%0d, touched words=%0d",
           tests_run, wb_reads, wb_writes, touched_count);
  if (errors == 0) begin
    $display("\n============================================");
    $display(" TESTBENCH PASS");
    $display("============================================\n");
  end else begin
    $display("\n============================================");
    $display(" TESTBENCH FAIL: %0d error(s)", errors);
    $display("============================================\n");
  end
  $finish;
end

endmodule