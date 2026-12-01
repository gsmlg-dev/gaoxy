defmodule Gaoxy.HTTP.WebSocket.IdleCloseTest do
  use ExUnit.Case, async: true
  @moduletag :unit

  alias Gaoxy.HTTP.{Connection, Exchange, WebSocket}

  defmodule Handler do
    def init(owner), do: {:ok, owner}
    def handle_in(_, owner), do: {:ok, owner}
    def handle_info(_, owner), do: {:ok, owner}
    def terminate(reason, owner), do: send(owner, {:terminated, reason})
  end

  defmodule Transport do
    def send(owner, bytes) do
      Kernel.send(owner, {:written, bytes})
      :ok
    end

    def getstat(_), do: {:ok, []}

    def close(owner) do
      Kernel.send(owner, :socket_closed)
      :ok
    end
  end

  defmodule Gate do
    use GenServer

    def start_link(owner), do: GenServer.start_link(__MODULE__, owner)

    @impl true
    def init(owner), do: {:ok, {owner, false}}

    @impl true
    def handle_call(:withhold_repartition, _from, {owner, false}),
      do: {:reply, :ok, {owner, true}}

    def handle_call({:repartition_until, _, _, _, _}, _from, {owner, true}) do
      send(owner, :close_accounting_attempted)
      {:noreply, {owner, false}}
    end

    def handle_call(request, _from, state)
        when elem(request, 0) in [
               :upgrade,
               :update_until,
               :repartition_until,
               :start_send_until,
               :finish_send,
               :begin_callback,
               :end_websocket_callback,
               :retain
             ],
        do: {:reply, :ok, state}
  end

  setup do
    gate = start_supervised!({Gate, self()})

    socket = %Hell.Socket{
      socket: self(),
      transport_module: Transport,
      read_timeout: 1_000,
      handshake_timeout: 1_000,
      silent_terminate_on_error: false,
      span: Hell.Telemetry.start_span(:connection, %{}, %{handler: Connection})
    }

    exchange = %Exchange{
      socket: socket,
      gate: gate,
      lease: make_ref(),
      buffer: "",
      limits: %{max_write_chunk: 1_024, max_header_bytes: 1_024, write_timeout: 1_000},
      request: %{
        method: "GET",
        version: :"HTTP/1.1",
        body: :none,
        headers: [
          {"upgrade", "websocket"},
          {"connection", "Upgrade"},
          {"sec-websocket-version", "13"},
          {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="}
        ]
      }
    }

    exchange = Exchange.fund(exchange, 4_096, 0, %{})
    assert {:ok, exchange} = WebSocket.prepare(exchange, {Handler, self(), []})
    assert {:continue, websocket} = WebSocket.start(exchange, %{})
    assert_receive {:written, <<"HTTP/1.1 101", _::binary>>}

    %{gate: gate, socket: socket, state: %{phase: :websocket, websocket: websocket}}
  end

  test "idle timeout sends a going-away frame and terminates the upgraded connection", context do
    assert :ok = Connection.terminate({:shutdown, :read_timeout}, {context.socket, context.state})

    assert_receive {:written, <<0x88, 2, 1001::16>>}
    assert_receive {:terminated, :timeout}
    assert_receive :socket_closed
  end

  test "idle timeout terminates even when close-frame accounting does not reply", context do
    assert :ok = GenServer.call(context.gate, :withhold_repartition)
    assert :ok = Connection.terminate({:shutdown, :read_timeout}, {context.socket, context.state})

    assert_receive :close_accounting_attempted
    assert_receive {:terminated, :timeout}
    assert_receive :socket_closed
    refute_receive {:written, _}, 0
  end
end
