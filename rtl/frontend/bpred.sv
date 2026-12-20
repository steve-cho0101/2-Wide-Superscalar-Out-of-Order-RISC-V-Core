// bpred.sv
// Branch predictor: the direction of conditional branches, and the targets
// of jalr jumps. Fetch computes every other target from the instruction
// itself, and takes return targets from the return address stack (ras.sv).
//
// PRED selects the direction predictor (see core_pkg):
//
//   PRED_BIMODAL  a table of BHT_ENTRIES 2-bit counters indexed by PC: taken
//                 if the counter is 2 or 3. Learns each branch's usual way.
//
//   PRED_TAGE     the bimodal table as the base, plus TAGE_TABLES tagged
//                 tables. Table i is indexed by the PC hashed with the last
//                 4, 8, 16 or 32 branch directions (global history), and each
//                 entry has a tag (to tell whose it is), a 3-bit counter and
//                 a 2-bit "useful" count. The table with the longest history
//                 whose tag matches gives the prediction (the provider); the
//                 next one down that matches, or the base, is the alternate.
//                 This learns branches whose direction depends on the
//                 branches before them: loop exits, alternating patterns,
//                 correlated ifs.
//
// Training happens at commit, in program order and only for committed
// branches, from the instruction's PC and the history it was predicted with.
// TAGE re-reads its tables then instead of carrying what it read at fetch;
// an entry may have changed in between, which only affects the training.
//
//   conditional branch:
//     - the provider's counter moves toward the outcome (the base's, if no
//       tagged table matched)
//     - if the provider and the alternate disagreed, the provider's useful
//       count goes up if it was right, down if not
//     - if the prediction was wrong and a longer-history table exists: take an
//       entry in the first longer table whose entry has useful = 0 (tag, weak
//       counter in the outcome's direction); if none, lower all their useful counts
//     - every 2048 branches, every useful count is halved, so old entries
//       can be replaced
//   jalr: the BTB entry for its PC gets the target
//
// The histories are folded (XORed down) to the index and tag widths straight
// from the full history each time. Hardware would keep the folded values in
// registers updated one bit per branch, and restore them on a misprediction;
// in simulation the full history is enough.
//
// TODO
//   [x] BHT: BHT_ENTRIES 2-bit saturating counters indexed by PC bits
//   [x] BTB: BTB_ENTRIES entries of {valid, tag, target}, for jalr only
//   [x] lookup: direction from the BHT (or TAGE); jalr target from the BTB
//   [x] returns: from the RAS (in fetch)
//   [x] update the BHT and BTB at commit
//   [x] RAS recovery: pointer carried with each instruction (see ras.sv)
//   [x] TAGE
//   [ ] TAGE's "use the alternate for a new entry" counter

module bpred
  import core_pkg::*;
#(
  parameter int PRED = PRED_TAGE
)(
  input  logic  clk,
  input  logic  rst,

  // Lookup (combinational, same cycle as fetch)
  input  word_t lookup_pc,
  input  ghr_t  lookup_ghr,
  output logic  pred_taken,       // direction, if it is a conditional branch
  output logic  btb_hit,          // a target is known, if it is a jalr
  output word_t btb_target,

  // Training (commit)
  input  logic  train_valid,      // a committed branch or jalr
  input  word_t train_pc,
  input  ghr_t  train_ghr,        // the history it was predicted with
  input  logic  train_cond,       // conditional branch
  input  logic  train_taken,
  input  logic  train_pred_taken, // what fetch predicted
  input  logic  train_jalr,
  input  word_t train_target      // jalr: where it went
);

  localparam int BHT_W  = $clog2(BHT_ENTRIES);
  localparam int BTB_W  = $clog2(BTB_ENTRIES);
  localparam int TIDX_W = $clog2(TAGE_ENTRIES);
  localparam int NT     = TAGE_TABLES;

  typedef logic [TIDX_W-1:0]     tidx_t;
  typedef logic [TAGE_TAG_W-1:0] ttag_t;

  // ---- Bimodal table (TAGE's base) -------------------------------------------------
  logic [1:0] bim [BHT_ENTRIES];   // 0, 1: not taken; 2, 3: taken

  function automatic logic [BHT_W-1:0] bim_idx(word_t pc);
    return pc[BHT_W+1:2];
  endfunction

  // ---- BTB: jalr targets ---------------------------------------------------------------
  logic                  btb_valid  [BTB_ENTRIES];
  logic [31:BTB_W+2]     btb_tag    [BTB_ENTRIES];
  word_t                 btb_tgt    [BTB_ENTRIES];
  logic [BTB_W-1:0]      bi;

  assign bi         = lookup_pc[BTB_W+1:2];
  assign btb_hit    = btb_valid[bi] && btb_tag[bi] == lookup_pc[31:BTB_W+2];
  assign btb_target = btb_tgt[bi];

  // ---- TAGE tagged tables -------------------------------------------------------------
  logic [2:0] t_ctr [NT][TAGE_ENTRIES];   // 0..3: not taken, 4..7: taken
  ttag_t      t_tag [NT][TAGE_ENTRIES];
  logic [1:0] t_u   [NT][TAGE_ENTRIES];   // useful
  logic [10:0] u_age;                     // branches trained since the useful counts were halved

  function automatic int hist_len(int i);
    return 4 << i;                        // 4, 8, 16, 32
  endfunction

  // XOR the newest len bits of history down to w bits
  function automatic logic [15:0] fold(ghr_t h, int len, int w);
    logic [15:0] r;
    r = '0;
    for (int k = 0; k < GHR_LEN; k++)
      if (k < len) r[k % w] = r[k % w] ^ h[k];
    return r;
  endfunction

  function automatic tidx_t t_index(int i, word_t pc, ghr_t h);
    return tidx_t'(pc[TIDX_W+1:2] ^ pc[2*TIDX_W+1:TIDX_W+2] ^ tidx_t'(fold(h, hist_len(i), TIDX_W)));
  endfunction

  function automatic ttag_t t_tagof(int i, word_t pc, ghr_t h);
    return ttag_t'(pc[TAGE_TAG_W+1:2] ^ ttag_t'(fold(h, hist_len(i), TAGE_TAG_W))
                   ^ ttag_t'({fold(h, hist_len(i), TAGE_TAG_W - 1), 1'b0}));
  endfunction

  // What the tables say for one PC and history
  typedef struct packed {
    logic [NT-1:0]         hit;
    logic [NT-1:0][TIDX_W-1:0] idx;
    logic [NT-1:0][TAGE_TAG_W-1:0] tg;
    logic                  prov_ok;    // some tagged table matched
    logic [1:0]            prov;       // the longest one
    logic                  pred;       // the prediction
    logic                  alt_pred;   // what the next one down (or the base) says
  } look_t;

  function automatic look_t tage_look(word_t pc, ghr_t h);
    look_t      l;
    logic       base;
    logic       alt_found;
    l    = '0;
    base = bim[bim_idx(pc)][1];
    for (int i = 0; i < NT; i++) begin
      l.idx[i] = t_index(i, pc, h);
      l.tg[i]  = t_tagof(i, pc, h);
      l.hit[i] = (t_tag[i][l.idx[i]] == l.tg[i]);
    end
    // provider: the longest matching table; alternate: the next matching one down
    l.pred     = base;
    l.alt_pred = base;
    alt_found  = 1'b0;
    for (int i = NT - 1; i >= 0; i--) begin
      if (l.hit[i]) begin
        if (!l.prov_ok) begin
          l.prov_ok = 1'b1;
          l.prov    = 2'(i);
          l.pred    = t_ctr[i][l.idx[i]][2];
        end else if (!alt_found) begin
          alt_found  = 1'b1;
          l.alt_pred = t_ctr[i][l.idx[i]][2];
        end
      end
    end
    return l;
  endfunction

  look_t lk, tr;
  always_comb begin
    lk = tage_look(lookup_pc, lookup_ghr);
    tr = tage_look(train_pc, train_ghr);
  end

  // ---- Lookup ---------------------------------------------------------------------------
  assign pred_taken = (PRED == PRED_TAGE) ? lk.pred : bim[bim_idx(lookup_pc)][1];

  // ---- Training ---------------------------------------------------------------------------
  function automatic logic [1:0] sat2(logic [1:0] c, logic up);
    return up ? ((c == 2'd3) ? c : c + 1'b1) : ((c == 2'd0) ? c : c - 1'b1);
  endfunction

  function automatic logic [2:0] sat3(logic [2:0] c, logic up);
    return up ? ((c == 3'd7) ? c : c + 1'b1) : ((c == 3'd0) ? c : c - 1'b1);
  endfunction

  logic do_cond, do_tage;
  assign do_cond = train_valid && train_cond;
  assign do_tage = do_cond && (PRED == PRED_TAGE);

  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < BHT_ENTRIES; i++) bim[i] <= 2'd1;   // weakly not taken
      for (int i = 0; i < BTB_ENTRIES; i++) btb_valid[i] <= 1'b0;
      for (int t = 0; t < NT; t++)
        for (int i = 0; i < TAGE_ENTRIES; i++) begin
          t_ctr[t][i] <= 3'd3;
          t_tag[t][i] <= '0;
          t_u[t][i]   <= '0;
        end
      u_age <= '0;
    end else begin
      // jalr target
      if (train_valid && train_jalr) begin
        btb_valid[train_pc[BTB_W+1:2]] <= 1'b1;
        btb_tag  [train_pc[BTB_W+1:2]] <= train_pc[31:BTB_W+2];
        btb_tgt  [train_pc[BTB_W+1:2]] <= train_target;
      end

      // Bimodal: always its own counter. TAGE: the base only when it provided.
      if (do_cond && (PRED != PRED_TAGE || !tr.prov_ok))
        bim[bim_idx(train_pc)] <= sat2(bim[bim_idx(train_pc)], train_taken);

      if (do_tage) begin
        // Provider: counter, and useful if it made a difference
        if (tr.prov_ok) begin
          t_ctr[tr.prov][tr.idx[tr.prov]] <= sat3(t_ctr[tr.prov][tr.idx[tr.prov]], train_taken);
          if (tr.pred != tr.alt_pred)
            t_u[tr.prov][tr.idx[tr.prov]] <= sat2(t_u[tr.prov][tr.idx[tr.prov]], tr.pred == train_taken);
        end

        // Mispredicted: give the branch an entry with a longer history
        if (train_pred_taken != train_taken && !(tr.prov_ok && int'(tr.prov) == NT - 1)) begin
          automatic bit done  = 1'b0;
          automatic int start = tr.prov_ok ? int'(tr.prov) + 1 : 0;
          for (int t = 0; t < NT; t++)
            if (t >= start && !done && t_u[t][tr.idx[t]] == 2'd0) begin
              done                 = 1'b1;
              t_tag[t][tr.idx[t]] <= tr.tg[t];
              t_ctr[t][tr.idx[t]] <= train_taken ? 3'd4 : 3'd3;   // weak, in the outcome's direction
            end
          if (!done)                                               // all in use: age them
            for (int t = 0; t < NT; t++)
              if (t >= start) t_u[t][tr.idx[t]] <= sat2(t_u[t][tr.idx[t]], 1'b0);
        end

        // Now and then, halve every useful count
        u_age <= u_age + 1'b1;
        if (u_age == '1)
          for (int t = 0; t < NT; t++)
            for (int i = 0; i < TAGE_ENTRIES; i++) t_u[t][i] <= t_u[t][i] >> 1;
      end
    end
  end

endmodule
