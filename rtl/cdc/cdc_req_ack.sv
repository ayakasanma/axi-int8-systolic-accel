// =============================================================================
// cdc_req_ack.sv — 2-phase toggle req/ack CDC handshake with quasi-static data
//
// Protocol:
//   - Source captures src_data into data_q and toggles req_tgl_q when
//     src_valid && src_ready (idle iff req_tgl_q == ack_tgl_sync).
//   - data_q remains completely stable from launch until ack_tgl_sync matches
//     req_tgl_q again.
//   - Destination synchronizes req_tgl_q via u_req_sync; when req_tgl_sync !=
//     ack_tgl_q, it captures data_q into dst_data_q, asserts a 1-cycle
//     dst_valid pulse, and toggles ack_tgl_q to match req_tgl_sync.
//   - u_ack_sync synchronizes ack_tgl_q back to src_clk.
//
// Normative SDC hook names:
//   data_q, req_tgl_q, ack_tgl_q, u_req_sync, u_ack_sync, dst_data_q
// =============================================================================
`default_nettype none

module cdc_req_ack #(
  parameter int WIDTH = 96
) (
  input  wire             src_clk,
  input  wire             src_rst_n,
  input  wire             src_valid,
  output wire             src_ready,
  input  wire [WIDTH-1:0] src_data,
  input  wire             dst_clk,
  input  wire             dst_rst_n,
  output wire             dst_valid,   // 1-cycle pulse on dst_clk
  output wire [WIDTH-1:0] dst_data
);

  // Source-domain state
  logic [WIDTH-1:0] data_q;
  logic             req_tgl_q;
  wire              ack_tgl_sync;
  wire              src_fire;

  // Destination-domain state
  wire              req_tgl_sync;
  logic             ack_tgl_q;
  logic             dst_valid_q;
  logic [WIDTH-1:0] dst_data_q;
  wire              dst_fire;

  // ---------------------------------------------------------------------------
  // Source domain
  // ---------------------------------------------------------------------------
  sync_2ff #(
    .WIDTH   (1),
    .RST_VAL (1'b0)
  ) u_ack_sync (
    .clk   (src_clk),
    .rst_n (src_rst_n),
    .d     (ack_tgl_q),
    .q     (ack_tgl_sync)
  );

  assign src_ready = (req_tgl_q == ack_tgl_sync);
  assign src_fire  = src_valid && src_ready;

  always_ff @(posedge src_clk or negedge src_rst_n) begin
    if (!src_rst_n) begin
      req_tgl_q <= 1'b0;
      data_q    <= '0;
    end else if (src_fire) begin
      req_tgl_q <= ~req_tgl_q;
      data_q    <= src_data;
    end
  end

  // ---------------------------------------------------------------------------
  // Destination domain
  // ---------------------------------------------------------------------------
  sync_2ff #(
    .WIDTH   (1),
    .RST_VAL (1'b0)
  ) u_req_sync (
    .clk   (dst_clk),
    .rst_n (dst_rst_n),
    .d     (req_tgl_q),
    .q     (req_tgl_sync)
  );

  assign dst_fire = (req_tgl_sync != ack_tgl_q);

  always_ff @(posedge dst_clk or negedge dst_rst_n) begin
    if (!dst_rst_n) begin
      ack_tgl_q   <= 1'b0;
      dst_valid_q <= 1'b0;
      dst_data_q  <= '0;
    end else begin
      dst_valid_q <= dst_fire;
      if (dst_fire) begin
        ack_tgl_q  <= req_tgl_sync;
        dst_data_q <= data_q;
      end
    end
  end

  assign dst_valid = dst_valid_q;
  assign dst_data  = dst_data_q;

endmodule

`default_nettype wire
