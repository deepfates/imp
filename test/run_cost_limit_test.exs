defmodule Imp.RunCostLimitTest do
  use ExUnit.Case, async: true

  alias Imp.Run

  defmodule Stub do
    defstruct [:owner, :index, :price]

    def request(lm, _request) do
      send(lm.owner, {:request, lm.index})
      {error, fields} = Map.pop(lm.price, :error)
      response = struct!(%Imp.Core.LMResponse{outputs: ["pong"]}, fields)
      if error, do: {:error, error, response}, else: {:ok, response}
    end
  end

  defmodule CallsLM do
    @behaviour Imp.Module
    defstruct [:owner, :prices, :signature]

    @impl true
    def call(%__MODULE__{owner: owner, prices: prices}, _inputs) do
      Run.register_cancellable(fn reason -> send(owner, {:cancelled, reason}) end)

      Enum.each(Enum.with_index(prices, 1), fn {price, index} ->
        lm = %Stub{owner: owner, index: index, price: price}
        Imp.LM.generate(lm, [%{role: :user, content: "ping"}], cache: false)
      end)

      {:ok, Imp.Prediction.new(%{answer: "ok"})}
    end
  end

  defp start(prices, opts) do
    {:ok, run} = Run.start(%CallsLM{owner: self(), prices: prices}, %{}, opts)
    on_exit(fn -> Run.stop(run) end)
    run
  end

  defp cancelled(prices, opts) do
    run = start(prices, opts)
    assert {:exit, :killed} = Task.yield(run.task, 5_000)
    assert_received {:cancelled, :max_cost_exceeded}
    refute_received {:cancelled, _}
    events = Run.events(run)
    terminals = Enum.filter(events, &(&1.kind in [:run_cancelled, :run_finished, :run_failed]))
    assert [%{kind: :run_cancelled, error: :max_cost_exceeded} = terminal] = terminals
    assert List.last(events) == terminal
    {events, terminal.metadata}
  end

  defp responses(events) do
    for event <- events, event.kind == :model_response, do: event.metadata
  end

  test "charges reach the limit exactly and prevent a third request" do
    price = %{cost: 0.25, estimated_cost: 8.0}
    {events, totals} = cancelled([price, price, price], max_cost: 0.5)
    assert_received {:request, 1}
    assert_received {:request, 2}
    refute_received {:request, 3}
    assert [first, last] = responses(events)
    assert %{cost_source: :cost, total_cost: 0.25} = first
    assert %{cost: 0.25, estimated_cost: 8.0, cost_source: :cost, total_cost: 0.5} = last
    assert %{max_cost: 0.5, total_cost: 0.5, charged_cost: 0.5, estimated_cost: 0} = totals
  end

  test "estimates alone can exceed the limit" do
    price = %{estimated_cost: 0.75}
    {events, totals} = cancelled([price, price], max_cost: 1)
    assert [first, last] = responses(events)
    assert %{cost_source: :estimated_cost, total_cost: 0.75} = first
    assert %{cost: nil, cost_source: :estimated_cost, total_cost: 1.5} = last
    assert %{max_cost: 1, total_cost: 1.5, charged_cost: 0, estimated_cost: 1.5} = totals
  end

  test "zero charges take precedence and unpriced calls leave spend unchanged" do
    prices = [%{cost: 0.5}, %{cost: 0, estimated_cost: 8}, %{}, %{estimated_cost: 0.5}]
    {events, totals} = cancelled(prices, max_cost: 1)

    assert Enum.map(responses(events), &{&1.cost_source, &1.total_cost}) ==
             [{:cost, 0.5}, {:cost, 0.5}, {nil, 0.5}, {:estimated_cost, 1.0}]

    assert %{charged_cost: 0.5, estimated_cost: 0.5, total_cost: 1.0} = totals
  end

  test "a failed first request with billed usage can cancel the run" do
    partial = %{cost: 1.0, usage: %{input_tokens: 2}, error: :interrupted}
    {events, totals} = cancelled([partial], max_cost: 1)
    assert Enum.any?(events, &(&1.kind == :model_response and &1.error == :interrupted))
    assert totals.charged_cost == 1.0
  end

  test "evicting earlier responses preserves spend and the triggering response" do
    {events, totals} = cancelled(List.duplicate(%{cost: 1}, 4), max_cost: 3, max_events: 2)
    assert Enum.map(events, & &1.kind) == [:capture_gap, :model_response, :run_cancelled]
    assert [%{total_cost: 3}] = responses(events)
    assert totals.total_cost == 3
    refute_received {:request, 4}
  end

  test "a response counts before its metadata is truncated" do
    price = %{cost: 1, metadata: %{detail: String.duplicate("x", 8_192)}}
    {events, totals} = cancelled([price], max_cost: 1, max_event_bytes: 2_048)
    assert [%{capture: %{truncated: true}}] = responses(events)
    assert totals.total_cost == 1
  end

  test "unlimited and under-budget runs finish normally" do
    for opts <- [[], [max_cost: 2]] do
      run = start([%{cost: 1}], opts)
      assert {:ok, %Imp.Prediction{}} = Task.await(run.task)
      events = Run.events(run)
      assert List.last(events).kind == :run_finished
      assert [response] = responses(events)

      if opts[:max_cost] do
        assert %{total_cost: 1, cost_source: :cost} = response
      else
        refute Map.has_key?(response, :total_cost)
        refute Map.has_key?(response, :cost_source)
      end
    end
  end

  test "invalid limits fail before work starts" do
    for limit <- [0, -1, -0.1, nil, :infinity, "1"] do
      assert_raise ArgumentError, ~r/max_cost/, fn -> start([%{}], max_cost: limit) end
    end

    refute_received {:request, _}
  end
end
