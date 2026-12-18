defmodule Imp.Run do
  @moduledoc """
  An addressable execution of an Imp program with ordered semantic events.

  `Imp.call/2` is the minimal program boundary. `Imp.Run` is the optional
  runtime boundary for hosts that need to observe a composed program while it
  is running, cancel its in-flight effects, or explicitly authorize validated
  ReActV2 and RLM tool effects. Observation and cancellation use the owned run
  context; authorization decisions are carried explicitly in `Imp.Execution`.
  Events describe Imp execution only: they contain no ACP, MCP, UI or transport
  concepts. One run-owned delivery process invokes the event sink serially, so
  a slow observer preserves event order without delaying cancellation or owner
  cleanup. A sink should still hand work off promptly, because a blocked sink
  holds up its own later events and barriers.

  The sink's return value is ignored. When a sink raises, throws or exits, the
  run's owner is sent
  `{:imp_run_event_sink_failed, run_id, %{sequence: sequence, kind: kind, reason: {class, reason}}}`,
  where `class` is `:error`, `:throw` or `:exit`, and delivery goes on with the
  next event. Imp does not know whether the sink stored the event before it
  failed (a store call that timed out may have landed), so it does not mark a
  hole itself; the host, which knows its store, decides what to record. The
  event is still in the snapshot.

  Stopping or cancelling a run ends delivery. `stop/1` first waits up to five
  seconds for the sink to finish what it has; `cancel_with_events/3` does not
  wait. The event the sink was holding is then reported as a sink failure
  with `reason` `:in_sink_when_stopped`, because it may have been stored, and
  each event after it, which the sink never received, is reported as
  `{:imp_run_event_undelivered, run_id, %{sequence: sequence, kind: kind}}`.
  `kind` is `nil` for an event the snapshot no longer holds. These reports
  are in the owner's mailbox when `stop/1` or `cancel_with_events/3` returns,
  after any report the sink's own failures produced, in sequence order, and
  each event is reported at most once. The same reports are sent when the
  sink's process dies outright, for example because it was linked to a
  process that crashed; the run's control then ends too, and so does the run:
  an effect in flight has its cancellation called with
  `{:run_control_ended, reason}` and the task is killed.

  `events/1` reads the retained native sequence independently of sink progress.
  `cancel_with_events/3` snapshots that sequence before cleanup, including one
  owner-recorded cancellation outcome. The snapshot is in-memory evidence, not a
  durable effects log: node or owner death loses it, and cancellation says
  nothing about whether an unfinished remote write landed. Persist authorization
  before dispatch when that guarantee is needed. `Imp.Run.Event.to_map/1`
  serializes a redacted event. Model request and response observations cover
  `Imp.LM.request/2`; ReActV2 and RLM emit the semantic tool call and result
  events, and each `:tool_result` carries `metadata.outcome`, the call's
  `Imp.Tool.outcome/1`.

  A `:model_request` carries the messages as its input and the rest of the
  request as metadata: `:options`, the request options with the tool
  definitions removed, and `:tools_hash`, a SHA-256 of those definitions (or
  `nil` when the request sent none). The definitions themselves are emitted
  once per distinct hash per run, as a `:tools_sent` event whose input is the
  tool list as sent, so a run's record holds every request whole without
  repeating a roster that does not change.

  Capture is bounded by `start/3`'s `:max_event_bytes`, `:max_events` and
  `:max_snapshot_bytes`. An oversized event payload becomes a digest and size
  marker before sink delivery. A failed event keeps a small error marker in its
  place, with the validated HTTP status, provider code and retryability when
  present and when the marker fits, never the error message or the request and
  response bodies. Snapshot eviction adds a `:capture_gap` marker. A sink
  receives every bounded event; the snapshot is a bounded recent window.

  `Imp.Run.Event.kinds/0` lists every event kind.
  """

  alias Imp.Run.Control

  @context_key :imp_run_control

  @enforce_keys [:task, :control, :id]
  defstruct [:task, :control, :id]

  @type t :: %__MODULE__{task: Task.t(), control: pid(), id: String.t()}

  @bound {:or, [:pos_integer, {:in, [:infinity]}]}

  @start_schema [
    event_sink: [
      type: {:fun, 1},
      doc:
        "Called with each `Imp.Run.Event`, in order, from one delivery process. " <>
          "Its return value is ignored; see the module documentation for what a " <>
          "sink that fails causes. When absent, events are only kept in the snapshot."
    ],
    authorize: [
      type: {:or, [{:fun, 1}, nil]},
      default: nil,
      doc:
        "Decides each ReActV2 and RLM tool call before it runs: a function of an " <>
          "`Imp.Execution.Authorization` returning `:allow`, `{:deny, reason}` or " <>
          "`{:cancel, reason}`. When absent, tool calls are not asked about."
    ],
    authorization_timeout: [
      type: :pos_integer,
      default: 30_000,
      doc:
        "Milliseconds `:authorize` has for one decision; a decision that takes " <>
          "longer is `{:deny, :authorization_timeout}`."
    ],
    admission: [
      type: {:custom, __MODULE__, :validate_admission, []},
      doc:
        "`{pool, limit}`: count the run in the host's pool `pool`, where at most " <>
          "`limit` runs hold a place at once, instead of the machine-wide pool. A " <>
          "full pool returns `{:error, :busy}` at once."
    ],
    id: [
      type: :string,
      doc: "The run's id. When absent, a random one is made."
    ],
    deadline: [
      type: {:custom, __MODULE__, :validate_deadline, []},
      doc:
        "Bounds the run with `Imp.Deadline`: milliseconds counted from the call to " <>
          "`start/3`, `:infinity`, or `{:deadline, absolute}` in monotonic " <>
          "milliseconds. It is capped by the caller's own deadline. When absent, " <>
          "the run inherits the caller's deadline, if any."
    ],
    request_retry: [
      type: :keyword_list,
      keys: [
        waits: [
          type: {:custom, __MODULE__, :validate_waits, []},
          required: true,
          doc:
            "Milliseconds to wait before each further attempt, in order, at least " <>
              "one. With a deadline, the last wait repeats; without one, the list is " <>
              "the bound. A provider's `retry-after` that asks for longer is waited " <>
              "instead. To send nothing again, leave the option out."
        ],
        reserve: [
          type: :non_neg_integer,
          default: 60_000,
          doc:
            "Milliseconds of the run's deadline a wait must leave untouched; a wait " <>
              "that would leave less is not taken, and the failure is returned."
        ]
      ],
      doc:
        "Sends a model request again, in the same run, after it fails with an " <>
          "error `Imp.Errors.retryable?/1` accepts (a 408, 425, 429 or 5xx, or a " <>
          "connection that failed). Each attempt is recorded as its own " <>
          "`:model_request` and `:model_response`, and a failed response that is " <>
          "followed by another attempt carries `retry_in_ms` in its metadata. A " <>
          "streamed request is not sent again, and a request made inside another " <>
          "request (an LM that wraps an LM) is sent again only by the outermost. " <>
          "An attempt that timed out may have been finished and billed by the " <>
          "provider without a response to record; without a deadline capping each " <>
          "attempt that is more likely, and a retry can then be billed twice. When " <>
          "absent, nothing is sent again."
    ],
    max_cost: [
      type: {:custom, __MODULE__, :validate_max_cost, []},
      doc:
        "Positive USD limit, unlimited when omitted. Each model response, including a " <>
          "partial response, counts its charge (even zero) or, if absent, its estimate. " <>
          "Unpriced responses add nothing. Metadata records `:cost_source` and `:total_cost`."
    ],
    max_event_bytes: [
      type: @bound,
      default: 65_536,
      doc:
        "Largest event, in bytes of its external term format, delivered and kept " <>
          "whole; a larger one becomes a digest and size marker. `:infinity` never " <>
          "measures an event."
    ],
    max_events: [
      type: @bound,
      default: 512,
      doc: "Events the snapshot keeps; older ones are evicted. `:infinity` evicts none."
    ],
    max_snapshot_bytes: [
      type: @bound,
      default: 4_194_304,
      doc:
        "Bytes the snapshot keeps; older events are evicted. `:infinity` evicts none. " <>
          "A host that must keep a complete record of a run sets all three bounds " <>
          "to `:infinity`."
    ]
  ]

  @doc """
  Starts an unlinked supervised program run owned by the calling process.

  By default a run takes a place in the machine-wide pool that all Imp tasks
  share, bounded by the `:async_max_workers` setting, and `start/3` waits for a
  place when the pool is full.

  Pass `admission: {pool, limit}` to count the run in a pool the host names
  instead, such as one per agent: at most `limit` runs hold a place in `pool` at
  once, and when it is full `start/3` returns `{:error, :busy}` straight away,
  having stopped the control process it started for the run and started no
  task. The host keeps its own queue and starts the next run when
  one of its runs ends. The limit is read on each start, so a host that changes
  its setting passes the new one. A run in a named pool does not count against
  the machine-wide pool. Tasks it starts inside itself take places in the
  machine-wide pool as usual, except a stream of Imp tasks the run enumerates
  itself, which runs one item at a time on the run's own place, as it does for
  any run.

  A run inherits the caller's `Imp.Deadline`, and `deadline: 30_000` bounds it
  further. Requests made through `Imp.Clients.ReqLLM` inside the run are capped
  to the time left, `Imp.Predict.ReActV2` makes no further request once it has
  passed, and tasks the run starts carry the same bound; a custom `Imp.LM`
  decides for itself whether to read it. The deadline does not bound the wait
  for a place in the pool: `start/3` waits as it does without one, and returns
  `{:error, :deadline_exceeded}`, having started no work, when the deadline
  passed while it waited. Nor does it interrupt a tool that is already
  running; use `cancel/2` for that.

  When spend reaches or exceeds `:max_cost`, the run cancels registered effects
  and kills its task. `events/1` records `:run_cancelled` with error
  `:max_cost_exceeded` and metadata `:max_cost`, `:total_cost`, `:charged_cost`
  and `:estimated_cost` (only estimates counted toward the limit). Enforcement
  happens on receipt of a response. That request can exceed the remaining
  budget and concurrent requests already dispatched can incur further charges.

  An option this function does not know raises `ArgumentError`, so a
  misspelled `:authorize` cannot start a run whose tool calls nobody is asked
  about.

  ## Options

  #{NimbleOptions.docs(@start_schema)}
  """
  @spec start(struct(), map() | keyword(), keyword()) :: {:ok, t()} | {:error, term()}
  def start(program, inputs, opts \\ []) do
    opts = Imp.Options.validate!(opts, @start_schema, "Imp.Run.start/3")
    event_sink = Keyword.get(opts, :event_sink, fn _event -> :ok end)
    authorize = opts[:authorize]
    authorization_timeout = opts[:authorization_timeout]
    admission = opts[:admission]
    max_cost = opts[:max_cost]
    deadline = Imp.Deadline.resolve(Keyword.get(opts, :deadline, :infinity))

    id = Keyword.get_lazy(opts, :id, &new_id/0)
    owner = self()

    execution =
      Imp.Execution.new(
        run_id: id,
        authorize: authorize,
        authorization_timeout: authorization_timeout,
        decision_owner: owner
      )

    with {:ok, control} <-
           Control.start(
             owner: self(),
             id: id,
             event_sink: event_sink,
             request_retry: opts[:request_retry],
             max_cost: max_cost,
             limits:
               Map.new(Keyword.take(opts, [:max_events, :max_event_bytes, :max_snapshot_bytes]))
           ) do
      # Cost cancellation needs the task attached before the first response.
      gated = deadline != :infinity or not is_nil(max_cost)
      gate = make_ref()

      body = fn ->
        if deadline != :infinity, do: Imp.Deadline.bind(deadline)

        gate_answer = if gated, do: await_gate(gate, owner), else: :go

        case gate_answer do
          :refuse -> {:error, :deadline_exceeded}
          :go -> run_body(control, program, inputs, execution)
        end
      end

      case start_task(body, admission) do
        {:ok, task} when gated ->
          # Admission may have waited for a place in the pool. A run whose
          # deadline passed meanwhile would fail its first request, so it is
          # not started at all. The task is told to return rather than being
          # killed, so its admission lease is released before `start/3`
          # returns and an immediate retry finds the place free.
          if Imp.Deadline.expired?(deadline) do
            send(task.pid, {gate, :refuse})
            Task.yield(task, :infinity)
            Control.force_stop(control)
            {:error, :deadline_exceeded}
          else
            :ok = Control.attach_task(control, task.pid)
            send(task.pid, {gate, :go})
            {:ok, %__MODULE__{task: task, control: control, id: id}}
          end

        {:ok, task} ->
          :ok = Control.attach_task(control, task.pid)
          {:ok, %__MODULE__{task: task, control: control, id: id}}

        {:error, :busy} ->
          Control.force_stop(control)
          {:error, :busy}
      end
    end
  end

  defp run_body(control, program, inputs, execution) do
    with_context(control, fn ->
      emit(:run_started, component: program.__struct__, input: inputs)
      result = Imp.Module.execute(program, inputs, execution)

      case result do
        {:ok, %Imp.Prediction{} = prediction} -> emit(:run_finished, output: prediction)
        {:error, {:execution_cancelled, reason}} -> emit(:run_cancelled, error: reason)
        {:error, reason} -> emit(:run_failed, error: reason)
        other -> emit(:run_failed, error: {:invalid_result, other})
      end

      result
    end)
  end

  @doc false
  def validate_waits([_ | _] = waits) do
    if Enum.all?(waits, &(is_integer(&1) and &1 > 0)),
      do: {:ok, waits},
      else: {:error, "expected a non-empty list of positive integers, got: #{inspect(waits)}"}
  end

  def validate_waits(other),
    do: {:error, "expected a non-empty list of positive integers, got: #{inspect(other)}"}

  @doc false
  def validate_admission({_pool, limit} = admission) when is_integer(limit) and limit > 0,
    do: {:ok, admission}

  def validate_admission(other),
    do: {:error, "expected {pool, limit} with a positive integer limit, got: #{inspect(other)}"}

  # A run with a deadline waits for `start/3` to check it once the run is
  # admitted, so that a run whose deadline has passed does no work.
  defp await_gate(gate, owner) do
    owner_monitor = Process.monitor(owner)

    receive do
      {^gate, answer} when answer in [:go, :refuse] ->
        Process.demonitor(owner_monitor, [:flush])
        answer

      {:DOWN, ^owner_monitor, :process, ^owner, _reason} ->
        exit(:shutdown)
    end
  end

  @doc false
  def validate_max_cost(limit) when is_number(limit) and limit > 0, do: {:ok, limit}
  def validate_max_cost(_other), do: {:error, "expected a positive number"}

  @doc false
  def validate_deadline(:infinity), do: {:ok, :infinity}

  def validate_deadline(milliseconds) when is_integer(milliseconds) and milliseconds >= 0,
    do: {:ok, milliseconds}

  def validate_deadline({:deadline, absolute} = deadline) when is_integer(absolute),
    do: {:ok, deadline}

  def validate_deadline(other),
    do:
      {:error,
       "expected a non-negative timeout in milliseconds, :infinity or {:deadline, absolute}, " <>
         "got: #{inspect(other)}"}

  defp start_task(body, nil), do: {:ok, Imp.Tasks.async_nolink(body)}
  defp start_task(body, {pool, limit}), do: Imp.Tasks.async_nolink_in_pool(body, pool, limit)

  @doc """
  Cancels registered effects before terminating the outer supervised task.

  The cancellations are given `timeout` between them, and the task another
  `timeout` to end before it is killed. A cancellation still running after its
  `timeout` is abandoned, so one that never returns delays the cancel by
  `timeout` rather than holding it.
  """
  @spec cancel(t(), term(), timeout()) :: :ok
  def cancel(run, reason \\ :cancelled, timeout \\ 5_000)

  def cancel(%__MODULE__{} = run, reason, timeout)
      when timeout == :infinity or (is_integer(timeout) and timeout > 0) do
    {:ok, _events} = cancel_with_events(run, reason, timeout)
    :ok
  end

  def cancel(%__MODULE__{}, _reason, timeout) do
    raise ArgumentError,
          "Imp.Run.cancel/3 expects :infinity or a positive timeout, got: #{inspect(timeout)}"
  end

  @doc "Returns the ordered redacted events retained by a running or completed run before stop."
  def events(%__MODULE__{control: control}), do: Control.events(control)

  @doc """
  Cancels a run and returns its terminal event snapshot before releasing control.

  This snapshot remains available even when an asynchronous event sink blocks.
  Cancellation does not imply an unfinished external write did not happen.
  """
  def cancel_with_events(run, reason \\ :cancelled, timeout \\ 5_000)

  def cancel_with_events(%__MODULE__{} = run, reason, timeout)
      when timeout == :infinity or (is_integer(timeout) and timeout > 0) do
    :ok = Control.cancel(run.control, reason, timeout)
    terminate_task(run.task.pid, timeout)
    events = Control.events(run.control)
    Control.force_stop(run.control)
    {:ok, events}
  end

  @doc """
  Releases the event/cancellation control process after a run completes.

  A run still going when its control is released is ended with it, as when
  its control ends for any other reason.
  """
  @spec stop(t()) :: :ok
  def stop(%__MODULE__{control: control}) do
    Control.stop(control)
  end

  @doc """
  Sends `{:imp_run_barrier, tag}` to `receiver` once every event the run
  emitted before this call has been handed to its `:event_sink`.

  A host that needs its sink to have seen a run's events before it acts, such
  as one that stores them and then reports the turn finished, waits for this
  message. The call exits when the run's control process is gone, and then the
  message never comes.
  """
  @spec barrier(t(), pid(), term()) :: :ok
  def barrier(%__MODULE__{control: control}, receiver, tag) when is_pid(receiver) do
    Control.barrier(control, receiver, tag)
  end

  @doc "Emits one ordered, redacted event when called inside an `Imp.Run`."
  @spec emit(atom(), keyword() | map()) :: :ok
  def emit(kind, attrs \\ []) when is_atom(kind) and (is_list(attrs) or is_map(attrs)) do
    case context() do
      control when is_pid(control) -> Control.emit(control, kind, Map.new(attrs))
      nil -> :ok
    end
  end

  @doc false
  # Per-run "have I already recorded this?" state, so an observation that only
  # has to be made once per run is made once. Returns true the first time the
  # run sees `key` and false afterwards; outside a run there is nothing to
  # record against, so it is always false.
  def first_seen?(key) do
    case context() do
      control when is_pid(control) -> Control.first_seen?(control, key)
      nil -> false
    end
  end

  @doc """
  Registers `fun` to be called with the cancel reason when the current run is
  cancelled, and returns a reference for `unregister_cancellable/1`.

  A host running work of its own inside a run, such as an external request or
  a process it started, registers how to stop it, so `cancel/3` stops that work
  too. Work registered after the run was cancelled is stopped at once, and the
  result is `nil`; so is work registered after the run's control has ended,
  whose `fun` is called with `{:run_control_ended, reason}`. Outside a run
  nothing is registered and the result is `nil`.
  """
  @spec register_cancellable((term() -> term())) :: reference() | nil
  def register_cancellable(fun) when is_function(fun, 1) do
    case context() do
      control when is_pid(control) -> Control.register(control, fun)
      nil -> nil
    end
  end

  @doc "Removes a registration `register_cancellable/1` made; `nil` is accepted and ignored."
  @spec unregister_cancellable(reference() | nil) :: :ok
  def unregister_cancellable(nil), do: :ok

  def unregister_cancellable(ref) when is_reference(ref) do
    case context() do
      control when is_pid(control) -> Control.unregister(control, ref)
      nil -> :ok
    end
  end

  @doc false
  def context, do: Process.get(@context_key)

  @doc false
  # The run's `request_retry:` option (`start/3`), or `nil` outside a run or
  # when it was not given. `Imp.LM.request/2` asks only after a request fails.
  def request_retry do
    case context() do
      control when is_pid(control) -> Control.request_retry(control)
      nil -> nil
    end
  catch
    :exit, _reason -> nil
  end

  @doc false
  def with_context(control, fun) when is_pid(control) and is_function(fun, 0) do
    previous = Process.get(@context_key, :unset)
    Process.put(@context_key, control)

    try do
      fun.()
    after
      case previous do
        :unset -> Process.delete(@context_key)
        value -> Process.put(@context_key, value)
      end
    end
  end

  @doc """
  Returns a new random identifier, `prefix` followed by `_` and 16 URL-safe
  characters, of the kind Imp gives runs, model calls and tool calls.

  A host recording its own events beside a run's uses it so its identifiers
  have the same shape.
  """
  @spec new_event_id(String.t()) :: String.t()
  def new_event_id(prefix \\ "event") when is_binary(prefix) do
    prefix <> "_" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
  end

  defp terminate_task(pid, timeout) do
    monitor = Process.monitor(pid)

    if Process.alive?(pid), do: Process.exit(pid, :shutdown)

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    after
      timeout ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
        end
    end
  end

  defp new_id, do: new_event_id("run")
end

defmodule Imp.Run.Event do
  @moduledoc """
  A single ordered, protocol-neutral execution event.

  `kinds/0` is the complete list of kinds Imp emits:

    * `:run_started`, `:run_finished`, `:run_failed`, `:run_cancelled` — the
      run's lifecycle. Exactly one of the last three ends a run;
      `:run_finished` carries the program's prediction as its `output`.
    * `:model_request`, `:model_response` — one `Imp.LM.request/2` call.
    * `:model_resend` — an attempt at a model call that failed and that the
      client sends again before the call's `:model_response`, such as a
      connection that closed or a 429; `metadata.model_call_id` names the
      call, `attempt` counts from 1 and `retry_in_ms` is the wait.
    * `:tools_sent` — the tool definitions a request sent, once per run per
      distinct roster.
    * `:tool_call`, `:tool_result` — one tool call a ReActV2 or RLM loop
      made, and what came of it; `metadata.outcome` is the call's
      `t:Imp.Tool.outcome/0`.
    * `:reasoning` — a thought the model reported.
    * `:context_projected` — older episodes left out of one request after a
      provider refused it for length.
    * `:capture_gap` — events evicted from the snapshot.

  A host may emit kinds of its own inside a run with `Imp.Run.emit/2`; they
  are atoms not in `kinds/0`. `Imp.Trajectory.to_atif/2` reads a stored event
  whose kind it does not know with the kind kept as the stored string.
  """

  @kinds [
    :run_started,
    :run_finished,
    :run_failed,
    :run_cancelled,
    :model_request,
    :model_response,
    :model_resend,
    :tools_sent,
    :tool_call,
    :tool_result,
    :reasoning,
    :context_projected,
    :capture_gap
  ]

  @typedoc "One of `kinds/0`."
  @type kind ::
          :run_started
          | :run_finished
          | :run_failed
          | :run_cancelled
          | :model_request
          | :model_response
          | :model_resend
          | :tools_sent
          | :tool_call
          | :tool_result
          | :reasoning
          | :context_projected
          | :capture_gap

  @doc "Every event kind Imp emits, in the order the module documentation lists them."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @enforce_keys [:run_id, :sequence, :kind]
  defstruct [
    :run_id,
    :sequence,
    :kind,
    :component,
    :timestamp,
    :input,
    :output,
    :reasoning,
    :tool_call_id,
    :tool_name,
    :error,
    metadata: %{}
  ]

  @doc "Serializes a native event for JSON storage, redacting again at the boundary."
  def to_map(%__MODULE__{} = event) do
    event |> Imp.Redaction.redact() |> Imp.Observability.Inspection.json_safe()
  end

  @type t :: %__MODULE__{
          run_id: String.t(),
          sequence: non_neg_integer(),
          kind: kind() | atom() | String.t(),
          component: module() | atom() | String.t() | nil,
          timestamp: String.t() | nil,
          input: term(),
          output: term(),
          reasoning: term(),
          tool_call_id: String.t() | nil,
          tool_name: atom() | String.t() | nil,
          error: term(),
          metadata: map()
        }
end

defmodule Imp.Run.Control do
  @moduledoc false

  use GenServer

  alias Imp.Run.{Event, EventDelivery}

  # How long cancellations called without a caller's timeout (the control
  # ending, its owner going down, work registered after a cancel) may take
  # before they are abandoned.
  @cancellation_bound 5_000

  def start(opts), do: GenServer.start(__MODULE__, opts)
  def events(pid), do: GenServer.call(pid, :events)

  # A response can synchronously cancel effects. Allow the same margin as cancel/3.
  def emit(pid, :model_response, attrs) do
    case GenServer.call(pid, {:emit, :model_response, attrs}, @cancellation_bound + 5_000) do
      :ok -> :ok
      :max_cost_exceeded -> exit(:shutdown)
    end
  end

  def emit(pid, kind, attrs), do: GenServer.call(pid, {:emit, kind, attrs})
  def first_seen?(pid, key), do: GenServer.call(pid, {:first_seen, key})
  def request_retry(pid), do: GenServer.call(pid, :request_retry)
  # A registration can reach a control that has already ended: a cancel
  # releases the control as soon as the task is down, while a process the run
  # started may still be registering. The control answers a register in the
  # same step that takes it, so a call that exits unanswered was never taken,
  # and nothing is left to cancel the work: it is cancelled here, as a
  # registration after a cancel is. A timeout says nothing about whether the
  # control took it, so that exit is left to the caller.
  def register(pid, fun) do
    GenServer.call(pid, {:register, fun})
  catch
    :exit, {reason, {GenServer, :call, _args}} when reason != :timeout ->
      spawn(fn ->
        call_cancellations([fun], {:run_control_ended, reason}, @cancellation_bound)
      end)

      nil
  end

  def unregister(pid, ref), do: GenServer.call(pid, {:unregister, ref})
  # The control waits up to `timeout` for the cancellations; the call allows
  # for that and for the rest of its work.
  def cancel(pid, reason, timeout) do
    call_timeout = if timeout == :infinity, do: :infinity, else: timeout + 5_000
    GenServer.call(pid, {:cancel, reason, timeout}, call_timeout)
  end

  def barrier(pid, receiver, tag), do: GenServer.call(pid, {:barrier, receiver, tag})
  def attach_task(pid, task_pid), do: GenServer.call(pid, {:attach_task, task_pid})

  def stop(pid) do
    if Process.alive?(pid) do
      delivery = GenServer.call(pid, :delivery)

      try do
        EventDelivery.drain(delivery, 5_000)
      catch
        :exit, _reason -> :ok
      end

      force_stop(pid)
    else
      :ok
    end
  catch
    :exit, _reason -> :ok
  end

  def force_stop(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal)
    :ok
  catch
    :exit, _reason -> :ok
  end

  @impl true
  def init(opts) do
    owner = Keyword.fetch!(opts, :owner)
    limits = Keyword.fetch!(opts, :limits)

    # Delivery is linked, and its death must reach `terminate/2` so that what
    # it had not delivered is reported.
    Process.flag(:trap_exit, true)
    progress = EventDelivery.new_progress()
    {:ok, delivery} = EventDelivery.start_link(Keyword.fetch!(opts, :event_sink), progress)

    {:ok,
     %{
       id: Keyword.fetch!(opts, :id),
       request_retry: Keyword.get(opts, :request_retry),
       delivery: delivery,
       progress: progress,
       reported: 0,
       sequence: 0,
       events: [],
       dropped_events: 0,
       snapshot_bytes: 0,
       limits: limits,
       max_cost: Keyword.get(opts, :max_cost),
       charged_cost: 0,
       estimated_cost: 0,
       terminal: nil,
       task_monitor: nil,
       cancellables: %{},
       owner: owner,
       owner_monitor: Process.monitor(owner),
       task_pid: nil,
       cancelled: nil,
       seen: MapSet.new()
     }}
  end

  @impl true
  def handle_call({:emit, :model_response, attrs}, _from, %{terminal: nil} = state)
      when is_number(state.max_cost) do
    state = record_response(state, attrs)
    # A child task may have emitted the response and survived the run task.
    {:reply, state.cancelled || :ok, state}
  end

  def handle_call({:emit, kind, attrs}, _from, state) do
    {:reply, :ok, record(state, kind, attrs)}
  end

  def handle_call(:request_retry, _from, state), do: {:reply, state.request_retry, state}

  def handle_call(:events, _from, state) do
    events = Enum.reverse(state.events)

    events =
      if state.dropped_events > 0 do
        first_sequence =
          case events do
            [first | _] -> first.sequence
            [] -> state.sequence
          end

        [
          %Event{
            run_id: state.id,
            sequence: first_sequence - 1,
            kind: :capture_gap,
            metadata: %{dropped_events: state.dropped_events, reason: :snapshot_capacity}
          }
          | events
        ]
      else
        events
      end

    {:reply, events, state}
  end

  def handle_call(:delivery, _from, state), do: {:reply, state.delivery, state}

  def handle_call({:first_seen, key}, _from, state) do
    if MapSet.member?(state.seen, key) do
      {:reply, false, state}
    else
      {:reply, true, %{state | seen: MapSet.put(state.seen, key)}}
    end
  end

  def handle_call({:register, fun}, _from, %{cancelled: nil} = state) do
    ref = make_ref()
    {:reply, ref, %{state | cancellables: Map.put(state.cancellables, ref, fun)}}
  end

  # Work registered after a cancel is cancelled at once, by a process linked
  # to this one that bounds it, so this control goes on answering meanwhile.
  def handle_call({:register, fun}, _from, state) do
    reason = state.cancelled
    spawn_link(fn -> call_cancellations([fun], reason, @cancellation_bound) end)
    {:reply, nil, state}
  end

  def handle_call({:unregister, ref}, _from, state) do
    {:reply, :ok, %{state | cancellables: Map.delete(state.cancellables, ref)}}
  end

  def handle_call({:attach_task, task_pid}, _from, state) when is_pid(task_pid) do
    {:reply, :ok, %{state | task_pid: task_pid, task_monitor: Process.monitor(task_pid)}}
  end

  def handle_call({:cancel, reason, timeout}, _from, %{cancelled: nil} = state) do
    {:reply, :ok, cancel_run(state, reason, timeout, %{})}
  end

  def handle_call({:cancel, _reason, _timeout}, _from, state), do: {:reply, :ok, state}

  def handle_call({:barrier, receiver, tag}, _from, state) do
    EventDelivery.barrier(state.delivery, receiver, tag)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, _task, reason}, %{task_monitor: monitor} = state) do
    # A killed task cannot emit its own terminal event. The run owner can.
    {:noreply,
     record(state, :run_failed, %{
       error: {:task_exit, reason},
       metadata: %{unfinished_effects: :unknown}
     })}
  end

  def handle_info({:DOWN, monitor, :process, owner, reason}, state)
      when monitor == state.owner_monitor and owner == state.owner do
    call_cancellations(Map.values(state.cancellables), {:owner_down, reason}, @cancellation_bound)

    if is_pid(state.task_pid) and Process.alive?(state.task_pid),
      do: Process.exit(state.task_pid, :kill)

    {:stop, :normal, %{state | cancellables: %{}}}
  end

  def handle_info({EventDelivery, :failed, failure}, state),
    do: {:noreply, report(state, failure)}

  def handle_info({:EXIT, delivery, reason}, %{delivery: delivery} = state),
    do: {:stop, {:event_delivery_exited, reason}, state}

  # Trapping exits is only for delivery's sake; any other exit signal ends
  # the run's control as it would have without trapping.
  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  @impl true
  def terminate(reason, state) do
    Process.unlink(state.delivery)
    monitor = Process.monitor(state.delivery)
    Process.exit(state.delivery, :kill)
    receive(do: ({:DOWN, ^monitor, :process, _pid, _reason} -> :ok))
    state |> report_pending_failures() |> report_undelivered()

    # The run does not outlive its control: whatever ended the control (its
    # sink's process dying, a stop), work still in flight is cancelled and the
    # task is ended, rather than left running until it next emits. This comes
    # after the reports, so an owner hears why before it sees the task end.
    # The cancellations come before the kill because some of what they end is
    # held by processes that end with the task (an RLM's model call is its
    # budget's to end); they are bounded, so one that does not return cannot
    # keep the task going.
    call_cancellations(
      Map.values(state.cancellables),
      {:run_control_ended, reason},
      @cancellation_bound
    )

    if is_pid(state.task_pid) and Process.alive?(state.task_pid),
      do: Process.exit(state.task_pid, :kill)

    :ok
  end

  # Every report reaches the owner from this process, so the owner's reports
  # are in sequence order and each event is reported once.
  defp report(state, failure) do
    send(state.owner, {:imp_run_event_sink_failed, state.id, failure})
    %{state | reported: failure.sequence + 1}
  end

  defp report_never_handed(state, event) do
    send(state.owner, {:imp_run_event_undelivered, state.id, event})
    %{state | reported: event.sequence + 1}
  end

  # Delivery sends a failure here before it records the event as finished,
  # and it is dead, so every failure it sent is already in this mailbox.
  defp report_pending_failures(state) do
    receive do
      {EventDelivery, :failed, failure} -> state |> report(failure) |> report_pending_failures()
    after
      0 -> state
    end
  end

  # Delivery is dead, so its progress no longer moves. Every event it had not
  # finished and that was not reported as failed is reported now: the one the
  # sink was holding may have been stored, and the ones after it were never
  # handed over, so they are reported as undelivered rather than as failures.
  defp report_undelivered(state) do
    {handed, finished} = EventDelivery.progress(state.progress)
    first = max(finished, state.reported)

    kinds =
      for event <- state.events,
          event.sequence >= first,
          into: %{},
          do: {event.sequence, event.kind}

    Enum.reduce(first..(state.sequence - 1)//1, state, fn sequence, state ->
      event = %{sequence: sequence, kind: Map.get(kinds, sequence)}

      if sequence < handed,
        do: report(state, Map.put(event, :reason, :in_sink_when_stopped)),
        else: report_never_handed(state, event)
    end)
  end

  defp record_response(state, attrs) do
    metadata = attrs[:metadata] || %{}

    {source, state} =
      case metadata do
        %{cost: cost} when is_number(cost) ->
          {:cost, %{state | charged_cost: state.charged_cost + cost}}

        %{estimated_cost: cost} when is_number(cost) ->
          {:estimated_cost, %{state | estimated_cost: state.estimated_cost + cost}}

        _ ->
          {nil, state}
      end

    total = state.charged_cost + state.estimated_cost
    metadata = Map.merge(metadata, %{cost_source: source, total_cost: total})
    state = record(state, :model_response, Map.put(attrs, :metadata, metadata))

    if total >= state.max_cost do
      totals = %{
        max_cost: state.max_cost,
        total_cost: total,
        charged_cost: state.charged_cost,
        estimated_cost: state.estimated_cost
      }

      state = cancel_run(state, :max_cost_exceeded, @cancellation_bound, totals)
      Process.exit(state.task_pid, :kill)
      state
    else
      state
    end
  end

  defp cancel_run(state, reason, timeout, metadata) do
    call_cancellations(Map.values(state.cancellables), reason, timeout)
    metadata = Map.put(metadata, :unfinished_effects, :unknown)
    state = record(state, :run_cancelled, %{error: reason, metadata: metadata})
    %{state | cancelled: reason, cancellables: %{}}
  end

  defp record(%{terminal: terminal} = state, _kind, _attrs) when not is_nil(terminal), do: state

  defp record(state, kind, attrs) do
    event = %Event{
      run_id: state.id,
      sequence: state.sequence,
      kind: kind,
      timestamp: DateTime.utc_now() |> DateTime.to_iso8601(),
      component: Map.get(attrs, :component),
      input: redact(Map.get(attrs, :input)),
      output: redact(Map.get(attrs, :output)),
      reasoning: redact(Map.get(attrs, :reasoning)),
      tool_call_id: Map.get(attrs, :tool_call_id),
      tool_name: Map.get(attrs, :tool_name),
      error: redact(Map.get(attrs, :error)),
      metadata: redact(Map.get(attrs, :metadata, %{}))
    }

    event = bound_event(event, state.limits.max_event_bytes)
    EventDelivery.deliver(state.delivery, event)
    terminal = if kind in [:run_finished, :run_failed, :run_cancelled], do: kind, else: nil

    %{
      state
      | sequence: state.sequence + 1,
        events: [event | state.events],
        terminal: terminal,
        snapshot_bytes: state.snapshot_bytes + :erlang.external_size(event)
    }
    |> bound_snapshot()
  end

  # `:infinity` is the absence of a bound, not a very large one: the event is
  # never measured, so a host that wants the whole record pays no digest cost.
  defp bound_event(event, :infinity), do: event

  defp bound_event(event, max_bytes) do
    bytes = :erlang.external_size(event)

    if bytes <= max_bytes do
      event
    else
      digest = :crypto.hash(:sha256, :erlang.term_to_binary(event)) |> Base.encode16(case: :lower)

      %{
        event
        | input: nil,
          output: nil,
          reasoning: nil,
          error: bounded_error(event.error),
          metadata:
            event.metadata
            |> Map.take([:model_call_id, :outcome])
            |> Map.put(:capture, %{truncated: true, original_bytes: bytes, sha256: digest})
      }
      |> fit_error_summary(max_bytes)
    end
  end

  defp fit_error_summary(%{error: nil} = event, _max_bytes), do: event

  defp fit_error_summary(event, max_bytes) do
    marker = %{event | error: %{truncated: true}}

    cond do
      :erlang.external_size(event) <= max_bytes -> event
      :erlang.external_size(marker) <= max_bytes -> marker
      # The existing capture envelope may itself exceed a very small limit.
      # Do not enlarge that envelope when even the failure marker cannot fit.
      true -> %{event | error: nil}
    end
  end

  defp bounded_error(nil), do: nil

  # Errors can carry an entire provider request. Keep failure distinguishable
  # from successful output without retaining messages, bodies, headers or cause.
  # Redaction has already run; even these named fields must have bounded shapes.
  defp bounded_error(error) when is_map(error) do
    error
    |> Map.take([:status, :provider_code, :retryable])
    |> Enum.reduce(%{truncated: true}, fn
      {:status, status}, summary when is_integer(status) and status in 100..599 ->
        Map.put(summary, :status, status)

      {:retryable, retryable}, summary when is_boolean(retryable) ->
        Map.put(summary, :retryable, retryable)

      {:provider_code, code}, summary when is_binary(code) and byte_size(code) <= 64 ->
        if Regex.match?(~r/\A[A-Za-z0-9_.:-]+\z/, code),
          do: Map.put(summary, :provider_code, code),
          else: summary

      _, summary ->
        summary
    end)
  end

  defp bounded_error(_error), do: %{truncated: true}

  defp bound_snapshot(state) do
    if over?(length(state.events), state.limits.max_events) or
         over?(state.snapshot_bytes, state.limits.max_snapshot_bytes) do
      {last, events} = List.pop_at(state.events, -1)

      bound_snapshot(%{
        state
        | events: events,
          dropped_events: state.dropped_events + 1,
          snapshot_bytes: state.snapshot_bytes - :erlang.external_size(last)
      })
    else
      state
    end
  end

  defp over?(_measured, :infinity), do: false
  defp over?(measured, limit), do: measured > limit

  # Each cancellation runs in a process of its own, all at once, so one that
  # does not return holds neither the others, nor this control, nor what the
  # caller does next. Past `bound` those still running are killed: whether
  # their effects were cancelled is as unknown as it was. They are linked to
  # the caller, so they end with it however it ends, and each ends normally
  # whatever its cancellation does (`guarded_cancel/2`), so the link reports
  # nothing else.
  defp call_cancellations([], _reason, _bound), do: :ok

  defp call_cancellations(funs, reason, bound) do
    deadline = if bound == :infinity, do: :infinity, else: now_ms() + bound

    running =
      Map.new(funs, fn fun ->
        pid = spawn_link(fn -> guarded_cancel(fun, reason) end)
        {Process.monitor(pid), pid}
      end)

    await_cancellations(running, deadline)
  end

  defp await_cancellations(running, _deadline) when map_size(running) == 0, do: :ok

  defp await_cancellations(running, deadline) do
    receive do
      {:DOWN, monitor, :process, _pid, _reason} when is_map_key(running, monitor) ->
        await_cancellations(Map.delete(running, monitor), deadline)
    after
      remaining(deadline) ->
        Enum.each(running, fn {monitor, pid} ->
          Process.demonitor(monitor, [:flush])
          Process.unlink(pid)
          Process.exit(pid, :kill)
        end)
    end
  end

  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: max(deadline - now_ms(), 0)

  defp now_ms, do: System.monotonic_time(:millisecond)

  # `safe_cancel/2` catches what a cancellation raises, throws or exits with,
  # but not an exit signal that ends its process, as a process it linked to
  # crashing would. So the cancellation runs in a process of its own and this
  # one, which traps exits, ends normally however that one ends, and ends it
  # when the caller it is linked to ends.
  defp guarded_cancel(fun, reason) do
    Process.flag(:trap_exit, true)
    worker = spawn_link(fn -> safe_cancel(fun, reason) end)

    receive do
      {:EXIT, ^worker, _reason} ->
        :ok

      {:EXIT, _caller, _reason} ->
        Process.exit(worker, :kill)
        :ok
    end
  end

  defp safe_cancel(fun, reason) do
    _ = fun.(reason)
    :ok
  rescue
    _error -> :ok
  catch
    _kind, _reason -> :ok
  end

  defp redact(nil), do: nil
  defp redact(value), do: Imp.Redaction.redact(value)
end

defmodule Imp.Run.EventDelivery do
  @moduledoc false

  use GenServer

  # Two counters shared with the run's control: how many events have been
  # handed to the sink, and how many the sink has finished with (returned,
  # raised, thrown or exited). The control reads them after this process is
  # dead to report what was not delivered. A sink failure is sent to the
  # control, which reports it to the owner, before the event counts as
  # finished; so once this process is dead the control holds every failure it
  # sent and can tell which events are already reported.
  @handed 1
  @finished 2

  def new_progress, do: :counters.new(2, [:atomics])

  def progress(progress),
    do: {:counters.get(progress, @handed), :counters.get(progress, @finished)}

  def start_link(sink, progress),
    do: GenServer.start_link(__MODULE__, {sink, self(), progress})

  def deliver(pid, event), do: GenServer.cast(pid, {:deliver, event})
  def barrier(pid, receiver, tag), do: GenServer.cast(pid, {:barrier, receiver, tag})
  def drain(pid, timeout), do: GenServer.call(pid, :drain, timeout)

  @impl true
  def init({sink, control, progress}),
    do: {:ok, %{sink: sink, control: control, progress: progress}}

  @impl true
  def handle_cast({:deliver, event}, state) do
    :counters.put(state.progress, @handed, event.sequence + 1)

    with {:error, reason} <- sink(state, event) do
      failure = %{sequence: event.sequence, kind: event.kind, reason: reason}
      send(state.control, {__MODULE__, :failed, failure})
    end

    :counters.put(state.progress, @finished, event.sequence + 1)
    {:noreply, state}
  end

  def handle_cast({:barrier, receiver, tag}, state) do
    send(receiver, {:imp_run_barrier, tag})
    {:noreply, state}
  end

  @impl true
  def handle_call(:drain, _from, state), do: {:reply, :ok, state}

  defp sink(state, event) do
    _ = state.sink.(event)
    :ok
  rescue
    error -> {:error, {:error, error}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end
end
