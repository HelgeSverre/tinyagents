module mod_types
  implicit none

  ! Agent kinds (1..3 for direct Fortran array indexing)
  integer, parameter :: AGENT_CODER    = 1
  integer, parameter :: AGENT_PLANNER  = 2
  integer, parameter :: AGENT_EXPLORER = 3

  ! Provider kinds
  integer, parameter :: PROV_OPENAI    = 1
  integer, parameter :: PROV_ANTHROPIC = 2

  ! Content block kinds
  integer, parameter :: BLK_TEXT        = 1
  integer, parameter :: BLK_TOOL_USE    = 2
  integer, parameter :: BLK_TOOL_RESULT = 3
  integer, parameter :: BLK_THINKING    = 4

  ! Log entry kinds
  integer, parameter :: ENT_SESSION_START  = 1
  integer, parameter :: ENT_MESSAGE        = 2
  integer, parameter :: ENT_TOOL_USE       = 3
  integer, parameter :: ENT_TOOL_RESULT    = 4
  integer, parameter :: ENT_DELEGATE_START = 5
  integer, parameter :: ENT_DELEGATE_END   = 6

  ! Stream / turn statuses
  integer, parameter :: ST_OK           = 0
  integer, parameter :: ST_CANCELLED    = 1
  integer, parameter :: ST_IDLE_TIMEOUT = 2
  integer, parameter :: ST_ERROR        = 3
  integer, parameter :: ST_LOOP_CAP     = 4
  integer, parameter :: ST_MAX_TOKENS   = 5

  type :: agent_cfg_t
    integer :: provider = PROV_OPENAI
    character(len=:), allocatable :: model
  end type

  type :: config_t
    type(agent_cfg_t) :: agents(3)
    character(len=:), allocatable :: openai_api_key
    character(len=:), allocatable :: anthropic_api_key
    character(len=:), allocatable :: openai_base_url
    character(len=:), allocatable :: anthropic_base_url
    character(len=:), allocatable :: reasoning_effort
    integer :: context_window = 1000000
    integer :: idle_timeout_s = 120
  end type

  type :: usage_t
    integer :: input = 0
    integer :: output = 0
    integer :: cache_read = 0
    logical :: present = .false.
  end type

  type :: content_block_t
    integer :: kind = BLK_TEXT
    character(len=:), allocatable :: text
    character(len=:), allocatable :: id
    character(len=:), allocatable :: name
    character(len=:), allocatable :: input_json
    logical :: is_error = .false.
  end type

  type :: log_entry_t
    integer :: kind = ENT_MESSAGE
    character(len=:), allocatable :: id
    character(len=:), allocatable :: ts
    character(len=:), allocatable :: raw_line

    ! session_start
    character(len=:), allocatable :: cwd
    character(len=:), allocatable :: git_branch
    logical :: has_git_branch = .false.
    character(len=:), allocatable :: model

    ! message / tool_use / tool_result
    character(len=:), allocatable :: agent
    character(len=:), allocatable :: role
    type(content_block_t), allocatable :: blocks(:)
    integer :: n_blocks = 0
    type(usage_t) :: usage
    character(len=:), allocatable :: stop_reason

    ! tool_use / tool_result
    character(len=:), allocatable :: call_id
    character(len=:), allocatable :: tool_name
    character(len=:), allocatable :: input_json
    logical :: is_error = .false.
    character(len=:), allocatable :: result_content
    logical :: truncated = .false.
    integer :: original_bytes = 0

    ! delegate_start / delegate_end
    character(len=:), allocatable :: from_agent
    character(len=:), allocatable :: to_agent
    character(len=:), allocatable :: parent_call_id
    character(len=:), allocatable :: brief
    character(len=:), allocatable :: summary
  end type

  type :: tool_result_t
    character(len=:), allocatable :: content
    logical :: is_error = .false.
    logical :: truncated = .false.
    integer :: original_bytes = 0
    character(len=:), allocatable :: summary_hint
    logical :: cancelled = .false.
  end type

  type :: req_msg_t
    character(len=:), allocatable :: role
    type(content_block_t), allocatable :: blocks(:)
    integer :: n_blocks = 0
  end type

  type :: task_item_t
    character(len=:), allocatable :: id
    character(len=:), allocatable :: status
    character(len=:), allocatable :: text
  end type

  type :: task_list_t
    character(len=:), allocatable :: id
    character(len=:), allocatable :: session_id
    character(len=:), allocatable :: created_at
    character(len=:), allocatable :: updated_at
    character(len=:), allocatable :: title
    type(task_item_t), allocatable :: items(:)
    integer :: n_items = 0
  end type

contains

  function agent_name(k) result(res)
    integer, intent(in) :: k
    character(len=:), allocatable :: res
    select case (k)
    case (AGENT_CODER);    res = "coder"
    case (AGENT_PLANNER);  res = "planner"
    case (AGENT_EXPLORER); res = "explorer"
    case default;          res = "coder"
    end select
  end function

  function agent_env_upper(k) result(res)
    integer, intent(in) :: k
    character(len=:), allocatable :: res
    select case (k)
    case (AGENT_CODER);    res = "CODER"
    case (AGENT_PLANNER);  res = "PLANNER"
    case (AGENT_EXPLORER); res = "EXPLORER"
    case default;          res = "CODER"
    end select
  end function

  logical function parse_agent_kind(s, k)
    character(len=*), intent(in) :: s
    integer, intent(out) :: k
    select case (s)
    case ("coder");    k = AGENT_CODER;    parse_agent_kind = .true.
    case ("planner");  k = AGENT_PLANNER;  parse_agent_kind = .true.
    case ("explorer"); k = AGENT_EXPLORER; parse_agent_kind = .true.
    case default;      k = AGENT_CODER;    parse_agent_kind = .false.
    end select
  end function

  function provider_name(p) result(res)
    integer, intent(in) :: p
    character(len=:), allocatable :: res
    if (p == PROV_ANTHROPIC) then
      res = "anthropic"
    else
      res = "openai"
    end if
  end function

  logical function parse_provider_kind(s, p)
    character(len=*), intent(in) :: s
    integer, intent(out) :: p
    select case (s)
    case ("openai");    p = PROV_OPENAI;    parse_provider_kind = .true.
    case ("anthropic"); p = PROV_ANTHROPIC; parse_provider_kind = .true.
    case default;       p = PROV_OPENAI;    parse_provider_kind = .false.
    end select
  end function

  function default_model(prov, agent) result(res)
    integer, intent(in) :: prov, agent
    character(len=:), allocatable :: res
    if (prov == PROV_OPENAI) then
      res = "gpt-6-luna"
    else
      if (agent == AGENT_EXPLORER) then
        res = "claude-haiku-5-5"
      else
        res = "claude-opus-5-5"
      end if
    end if
  end function

  function entry_type_name(k) result(res)
    integer, intent(in) :: k
    character(len=:), allocatable :: res
    select case (k)
    case (ENT_SESSION_START);  res = "session_start"
    case (ENT_MESSAGE);        res = "message"
    case (ENT_TOOL_USE);       res = "tool_use"
    case (ENT_TOOL_RESULT);    res = "tool_result"
    case (ENT_DELEGATE_START); res = "delegate_start"
    case (ENT_DELEGATE_END);   res = "delegate_end"
    case default;              res = "unknown"
    end select
  end function

  subroutine append_block(blocks, n, blk)
    type(content_block_t), allocatable, intent(inout) :: blocks(:)
    integer, intent(inout) :: n
    type(content_block_t), intent(in) :: blk
    type(content_block_t), allocatable :: tmp(:)
    integer :: cap
    if (.not. allocated(blocks)) then
      allocate(blocks(4))
    else if (n >= size(blocks)) then
      cap = size(blocks) * 2
      allocate(tmp(cap))
      tmp(1:n) = blocks(1:n)
      call move_alloc(tmp, blocks)
    end if
    n = n + 1
    blocks(n) = blk
  end subroutine

end module mod_types
