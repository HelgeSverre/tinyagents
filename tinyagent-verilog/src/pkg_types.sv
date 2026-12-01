package pkg_types;

  typedef enum logic [1:0] {
    AGENT_CODER    = 2'd0,
    AGENT_PLANNER  = 2'd1,
    AGENT_EXPLORER = 2'd2
  } agent_e;

  typedef enum logic [0:0] {
    PROV_OPENAI    = 1'd0,
    PROV_ANTHROPIC = 1'd1
  } provider_e;

  typedef enum logic [1:0] {
    BLK_TEXT        = 2'd0,
    BLK_TOOL_USE    = 2'd1,
    BLK_TOOL_RESULT = 2'd2,
    BLK_THINKING    = 2'd3
  } blk_kind_e;

  typedef enum logic [2:0] {
    ENT_SESSION_START  = 3'd0,
    ENT_MESSAGE        = 3'd1,
    ENT_TOOL_USE       = 3'd2,
    ENT_TOOL_RESULT    = 3'd3,
    ENT_DELEGATE_START = 3'd4,
    ENT_DELEGATE_END   = 3'd5
  } ent_kind_e;

  typedef enum logic [2:0] {
    ST_OK           = 3'd0,
    ST_CANCELLED    = 3'd1,
    ST_IDLE_TIMEOUT = 3'd2,
    ST_ERROR        = 3'd3,
    ST_LOOP_CAP     = 3'd4,
    ST_MAX_TOKENS   = 3'd5
  } status_e;

  // Hardware 10-bit Tool Capability Mask ROM:
  // bit 0: bash, 1: grep, 2: read, 3: write, 4: read_history,
  // bit 5: task_create, 6: task_update, 7: task_list, 8: task_get_active, 9: delegate
  localparam int N_TOOLS = 10;
  localparam logic [N_TOOLS-1:0] TOOL_MASK [0:2] = '{
    10'b1111111111, // AGENT_CODER: all 10 tools
    10'b1111110110, // AGENT_PLANNER: grep, read, read_history, task_*, delegate (no bash/write)
    10'b0000010111  // AGENT_EXPLORER: bash, grep, read, read_history
  };

  typedef struct {
    provider_e provider;
    string     model;
  } agent_cfg_t;

  class config_c;
    agent_cfg_t agents [0:2];
    string openai_api_key;
    string anthropic_api_key;
    string openai_base_url;
    string anthropic_base_url;
    string reasoning_effort;
    int    context_window;
    int    idle_timeout_s;

    function new();
      context_window = 1000000;
      idle_timeout_s = 120;
    endfunction
  endclass

  typedef struct {
    int input_tok;
    int output_tok;
    int cache_read;
    bit present;
  } usage_t;

  typedef struct {
    blk_kind_e kind;
    string     text;
    string     id;
    string     name;
    string     input_json;
    bit        is_error;
  } content_block_t;

  class log_entry_c;
    ent_kind_e      kind;
    string          id;
    string          ts;
    string          raw_line;

    string          cwd;
    string          git_branch;
    bit             has_git_branch;
    string          model;

    string          agent;
    string          role;
    content_block_t blocks[$];
    usage_t         usage;
    string          stop_reason;

    string          call_id;
    string          tool_name;
    string          input_json;
    bit             is_error;
    string          result_content;
    bit             truncated;
    int             original_bytes;

    string          from_agent;
    string          to_agent;
    string          parent_call_id;
    string          brief;
    string          summary;

    function new(input ent_kind_e k = ENT_MESSAGE);
      kind = k;
      usage = '{0, 0, 0, 1'b0};
    endfunction
  endclass

  typedef struct {
    string content;
    bit    is_error;
    bit    truncated;
    int    original_bytes;
    string summary_hint;
    bit    cancelled;
  } tool_result_t;

  class req_msg_c;
    string          role;
    content_block_t blocks[$];
    function new(input string r = "user");
      role = r;
    endfunction
  endclass

  typedef struct {
    string id;
    string status;
    string text;
  } task_item_t;

  class task_list_c;
    string      id;
    string      session_id;
    string      created_at;
    string      updated_at;
    string      title;
    task_item_t items[$];
  endclass

  function automatic string agent_name(input agent_e k);
    case (k)
      AGENT_CODER:    return "coder";
      AGENT_PLANNER:  return "planner";
      AGENT_EXPLORER: return "explorer";
      default:        return "coder";
    endcase
  endfunction

  function automatic string agent_env_upper(input agent_e k);
    case (k)
      AGENT_CODER:    return "CODER";
      AGENT_PLANNER:  return "PLANNER";
      AGENT_EXPLORER: return "EXPLORER";
      default:        return "CODER";
    endcase
  endfunction

  function automatic bit parse_agent_kind(input string s, output agent_e k);
    if (s == "coder")         begin k = AGENT_CODER;    return 1'b1; end
    else if (s == "planner")  begin k = AGENT_PLANNER;  return 1'b1; end
    else if (s == "explorer") begin k = AGENT_EXPLORER; return 1'b1; end
    k = AGENT_CODER;
    return 1'b0;
  endfunction

  function automatic string provider_name(input provider_e p);
    return (p == PROV_ANTHROPIC) ? "anthropic" : "openai";
  endfunction

  function automatic bit parse_provider_kind(input string s, output provider_e p);
    if (s == "openai")         begin p = PROV_OPENAI;    return 1'b1; end
    else if (s == "anthropic") begin p = PROV_ANTHROPIC; return 1'b1; end
    p = PROV_OPENAI;
    return 1'b0;
  endfunction

  function automatic string default_model(input provider_e p, input agent_e a);
    if (p == PROV_OPENAI) return "gpt-6-luna";
    return (a == AGENT_EXPLORER) ? "claude-haiku-5-5" : "claude-opus-5-5";
  endfunction

  function automatic string entry_type_name(input ent_kind_e k);
    case (k)
      ENT_SESSION_START:  return "session_start";
      ENT_MESSAGE:        return "message";
      ENT_TOOL_USE:       return "tool_use";
      ENT_TOOL_RESULT:    return "tool_result";
      ENT_DELEGATE_START: return "delegate_start";
      ENT_DELEGATE_END:   return "delegate_end";
      default:            return "unknown";
    endcase
  endfunction

endpackage
