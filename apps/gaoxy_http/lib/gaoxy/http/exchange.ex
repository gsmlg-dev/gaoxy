defmodule Gaoxy.HTTP.Exchange do
  @moduledoc "One request's socket, admission lease, framing and response state."
  alias Gaoxy.HTTP.HTTP1.Body
  alias Hell.Socket
  alias Gaoxy.Admission

  defstruct [
    :request,
    :socket,
    :gate,
    :lease,
    :deadline,
    :limits,
    :body,
    :buffer,
    :peer,
    :local,
    :service,
    :instance,
    discovery: nil,
    stream_timeout: nil,
    response: :unset,
    response_trailers: [],
    close: false,
    route_bytes: 0,
    resource_pins: [],
    protocol_bytes: 0,
    funding: nil,
    body_window: nil,
    adapter_body_bytes: 0,
    poll_buffer_bytes: 0,
    transport: nil,
    transport_state: nil,
    secure: nil,
    ssl: nil,
    peer_cert: nil,
    expect_sent: false
  ]

  @type t :: %__MODULE__{}

  @doc "Selects a streaming response lifetime before response start; request reads remain finite."
  def put_stream_timeout(%{response: :unset} = exchange, timeout)
      when timeout in [:request, :infinity] or (is_integer(timeout) and timeout > 0),
      do: %{exchange | stream_timeout: timeout}

  def put_stream_timeout(_, _),
    do:
      raise(
        ArgumentError,
        "stream timeout requires an unsent response and :request, :infinity or positive milliseconds"
      )

  @doc false
  def begin_stream(exchange) do
    timeout = exchange.stream_timeout || Map.get(exchange.limits, :stream_timeout, :request)

    cond do
      timeout == :request ->
        {:ok, exchange}

      exchange.response != :unset ->
        {:error, :invalid_response_state}

      exchange.transport not in [nil, Gaoxy.HTTP.HTTP2.Transport] ->
        {:error, :unsupported_stream_timeout}

      not body_complete?(exchange) ->
        {:error, :unconsumed_request_body}

      Gaoxy.Lifecycle.remaining(exchange.deadline) == 0 ->
        {:error, :timeout}

      true ->
        deadline = if timeout == :infinity, do: :infinity, else: Gaoxy.Lifecycle.deadline(timeout)

        with :ok <-
               settle_funding(exchange),
             :ok <-
               Admission.begin_stream(
                 exchange.gate,
                 exchange.lease,
                 accounting(exchange, retained_bytes(exchange)),
                 deadline,
                 min(Gaoxy.Lifecycle.remaining(exchange.deadline), 5_000)
               ),
             :ok <- begin_transport_stream(exchange, deadline),
             do: {:ok, %{exchange | deadline: deadline}}
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :closed}
  end

  defp begin_transport_stream(%{transport: nil}, _deadline), do: :ok

  defp begin_transport_stream(exchange, deadline),
    do: Gaoxy.HTTP.HTTP2.Transport.operation(exchange, {:begin_stream, deadline})

  def new(request, socket, gate, lease, deadline, limits, buffer) do
    with {:ok, peer} <- Socket.peername(socket),
         {:ok, local} <- Socket.sockname(socket) do
      %__MODULE__{
        request: request,
        socket: socket,
        gate: gate,
        lease: lease,
        deadline: deadline,
        limits: limits,
        body: Body.new(request.body, limits),
        buffer: buffer,
        peer: peer,
        local: local,
        close: not request.keep_alive
      }
    end
  end

  def plug_conn(exchange) do
    Code.ensure_loaded!(Gaoxy.PlugAdapter)

    request = exchange.request
    scheme = if secure?(exchange), do: "https", else: "http"

    uri = %URI{
      scheme: scheme,
      host: request.host || "localhost",
      port: request.port || if(scheme == "https", do: 443, else: 80),
      path: request.path,
      query: request.query_string
    }

    Plug.Conn.Adapter.conn(
      {Gaoxy.PlugAdapter, exchange},
      request.method,
      uri,
      elem(exchange.peer, 0),
      request.headers
    )
    |> Map.put(:private, %{gaoxy_http_version: request.version})
  end

  def read_body(exchange, credit, read_timeout) do
    if is_integer(read_timeout) and read_timeout > 0 do
      case read_body_step(exchange, credit, read_timeout) do
        {:pending, _exchange} ->
          {:error, :timeout}

        {:error, {:request_error, status, reason}, _exchange} ->
          raise Gaoxy.HTTP.RequestError, message: inspect(reason), plug_status: status

        {:error, reason, _exchange} ->
          {:error, reason}

        result ->
          result
      end
    else
      reason =
        if is_integer(credit) and credit > 0,
          do: :invalid_read_timeout,
          else: :invalid_read_length

      {:error, reason}
    end
  end

  @doc "Reads at most one credited body piece, retaining state when the finite wait expires."
  def read_body_step(%{request: %{body: :tunnel}} = exchange, _, _),
    do: {:error, :unsupported_tunnel_body, exchange}

  def read_body_step(%{body: :tunnel} = exchange, _, _),
    do: {:error, :unsupported_tunnel_body, exchange}

  def read_body_step(%{transport: module} = exchange, credit, wait_ms) when not is_nil(module),
    do: module.read_body_step(exchange, credit, wait_ms)

  def read_body_step(exchange, credit, wait_ms),
    do: read_body_step(exchange, credit, wait_ms, :bounded_step)

  @doc false
  def read_body_step(%{request: %{body: :tunnel}} = exchange, credit, wait_ms, _),
    do: read_body_step(exchange, credit, wait_ms)

  def read_body_step(%{body: :tunnel} = exchange, credit, wait_ms, _),
    do: read_body_step(exchange, credit, wait_ms)

  def read_body_step(%{transport: module} = exchange, credit, wait_ms, :per_socket_read)
      when not is_nil(module),
      do: read_body_step(exchange, credit, wait_ms)

  def read_body_step(exchange, credit, wait_ms, timing) do
    cond do
      not is_integer(credit) or credit <= 0 ->
        {:error, :invalid_read_length, exchange}

      not is_integer(wait_ms) or wait_ms < 0 ->
        {:error, :invalid_read_timeout, exchange}

      Gaoxy.Lifecycle.remaining(exchange.deadline) <= 0 ->
        {:error, :timeout, exchange}

      true ->
        read_deadline =
          if timing == :per_socket_read,
            do: {exchange.deadline, wait_ms},
            else: min(exchange.deadline, Gaoxy.Lifecycle.deadline(wait_ms))

        case maybe_continue(exchange) do
          {:ok, exchange} ->
            do_read_body(exchange, min(credit, exchange.limits.max_read_chunk), read_deadline)

          {:error, reason, exchange} ->
            {:error, reason, exchange}
        end
    end
  end

  @doc "Polls bounded socket input for peer closure, retaining it for the next request or body read."
  def poll_connection(%{transport: module} = exchange, wait_ms) when not is_nil(module),
    do: module.poll_connection(exchange, wait_ms)

  def poll_connection(exchange, wait_ms) do
    cond do
      not is_integer(wait_ms) or wait_ms < 0 ->
        {:error, :invalid_read_timeout, exchange}

      Gaoxy.Lifecycle.remaining(exchange.deadline) <= 0 ->
        {:error, :timeout, exchange}

      byte_size(exchange.buffer) > exchange.limits.max_buffer_bytes ->
        {:error, :buffer_limit, exchange}

      true ->
        capacity = exchange.limits.max_buffer_bytes - byte_size(exchange.buffer)

        size =
          if capacity == 0, do: 1, else: min(capacity, min(8_192, exchange.limits.max_read_chunk))

        case reserve_poll(exchange, size) do
          {:ok, next, size} -> recv_connection(next, size, wait_ms)
          {:error, reason} -> {:error, reason, exchange}
        end
    end
  end

  defp reserve_poll(exchange, size) do
    # The old buffer, received batch and concatenation can coexist. Keep the
    # complete peak charged across idle polls until the request is released.
    next = %{
      exchange
      | poll_buffer_bytes:
          max(exchange.poll_buffer_bytes, 2 * (byte_size(exchange.buffer) + size))
    }

    case update_body_retention(next, retained_bytes(next)) do
      :ok -> {:ok, next, size}
      {:error, :byte_limit} when size > 1 -> reserve_poll(exchange, div(size, 2))
      error -> error
    end
  end

  defp recv_connection(exchange, size, wait_ms) do
    read_deadline = min(exchange.deadline, Gaoxy.Lifecycle.deadline(wait_ms))
    result = recv_poll_chunk(exchange.socket, size, read_deadline, exchange.deadline)

    case result do
      {:ok, _byte} when byte_size(exchange.buffer) == exchange.limits.max_buffer_bytes ->
        # A full buffer is valid. Only an observed excess byte rejects it; do not
        # concatenate that byte or retain more than the configured input limit.
        {:error, :buffer_limit, exchange}

      {:ok, bytes} ->
        exchange = %{exchange | buffer: exchange.buffer <> bytes}

        case update_body_retention(exchange, retained_bytes(exchange)) do
          :ok -> {:more, exchange}
          {:error, reason} -> {:error, reason, exchange}
        end

      {:error, reason, bytes} ->
        exchange = %{exchange | buffer: exchange.buffer <> bytes}
        _ = update_body_retention(exchange, retained_bytes(exchange))
        {:error, reason, exchange}

      {:error, reason} ->
        _ = update_body_retention(exchange, retained_bytes(exchange))
        if reason == :timeout, do: wait_expired(exchange), else: {:error, reason, exchange}
    end
  end

  defp recv_poll_chunk(socket, size, read_deadline, request_deadline) do
    cond do
      Gaoxy.Lifecycle.remaining(request_deadline) <= 0 ->
        {:error, :timeout}

      size == 1 ->
        Socket.recv(socket, 1, Gaoxy.Lifecycle.remaining(read_deadline))

      true ->
        # A positive length is exact. After a short probe, another oversized
        # exact read can discard buffered input on EOF, even with zero wait.
        case Socket.recv(socket, size, 0) do
          {:error, :timeout} ->
            recv_poll_prefix(socket, size, read_deadline, request_deadline, "")

          result ->
            result
        end
    end
  end

  defp recv_poll_prefix(_socket, size, _read_deadline, _request_deadline, bytes)
       when byte_size(bytes) == size,
       do: {:ok, bytes}

  defp recv_poll_prefix(socket, size, read_deadline, request_deadline, bytes) do
    result =
      if Gaoxy.Lifecycle.remaining(request_deadline) <= 0,
        do: {:error, :timeout},
        else:
          Socket.recv(
            socket,
            1,
            if(bytes == "", do: Gaoxy.Lifecycle.remaining(read_deadline), else: 0)
          )

    case result do
      {:ok, byte} ->
        recv_poll_prefix(socket, size, read_deadline, request_deadline, bytes <> byte)

      {:error, :timeout} when bytes != "" ->
        {:ok, bytes}

      {:error, reason} when bytes != "" ->
        {:error, reason, bytes}

      error ->
        error
    end
  end

  defp maybe_continue(%{request: %{expect_continue: true}, expect_sent: false} = exchange) do
    # A failed write may have sent a prefix; never replay the informational head.
    exchange = %{exchange | expect_sent: true}

    case send_continue(exchange) do
      :ok -> {:ok, exchange}
      {:error, reason} -> {:error, reason, exchange}
    end
  end

  defp maybe_continue(exchange), do: {:ok, exchange}

  defp send_continue(exchange), do: send_continue(exchange, "HTTP/1.1 100 Continue\r\n\r\n")
  defp send_continue(_, ""), do: :ok

  defp send_continue(exchange, pending) do
    size = min(byte_size(pending), Map.get(exchange.limits, :max_write_chunk, 16_384))
    <<bytes::binary-size(^size), rest::binary>> = pending
    operation = make_ref()
    deadline = min(exchange.deadline, Gaoxy.Lifecycle.deadline(exchange.limits.write_timeout))

    result =
      with :ok <- reserve_body_retention(exchange, byte_size(bytes)),
           :ok <-
             Admission.start_send_until(
               exchange.gate,
               exchange.lease,
               byte_size(bytes),
               operation,
               deadline
             ) do
        {result, outcome} = send_continue_window(exchange, bytes)
        _ = Admission.finish_send_async(exchange.gate, exchange.lease, operation, outcome)
        result
      end

    result =
      case update_body_retention(exchange, retained_bytes(exchange)) do
        :ok ->
          result

        error ->
          defer_body_retention(exchange, retained_bytes(exchange))
          if result == :ok, do: error, else: result
      end

    case result do
      :ok -> send_continue(exchange, rest)
      error -> error
    end
  end

  defp send_continue_window(exchange, bytes) do
    case Gaoxy.Lifecycle.remaining(exchange.deadline) do
      0 ->
        {{:error, :timeout}, {:error, :not_submitted}}

      remaining ->
        timeout = min(exchange.limits.write_timeout, remaining)

        case Socket.setopts(exchange.socket, send_timeout: timeout, send_timeout_close: true) do
          :ok ->
            result = Socket.send(exchange.socket, bytes)
            {result, result}

          error ->
            {error, {:error, :not_submitted}}
        end
    end
  end

  defp do_read_body(exchange, credit, read_deadline) do
    # Decoding can retain the input while producing a body piece and copied tail.
    case reserve_body_retention(exchange, byte_size(exchange.buffer)) do
      :ok -> decode_body(exchange, credit, read_deadline)
      {:error, reason} -> {:error, reason, exchange}
    end
  end

  defp decode_body(exchange, credit, read_deadline) do
    # Install each framing transition before the next one can fail. Body.read/3
    # intentionally returns no decoder on malformed input.
    count = decode_size(exchange.body.phase, exchange.buffer, credit)
    <<input::binary-size(^count), tail::binary>> = exchange.buffer

    case Body.read(exchange.body, input, credit) do
      {kind, bytes, body, rest} ->
        progressed = body != exchange.body or byte_size(rest) < count
        exchange = %{exchange | body: body, buffer: rest <> tail}

        case update_body_retention(exchange, retained_bytes(exchange)) do
          :ok ->
            cond do
              kind != :more or bytes != "" -> {kind, bytes, exchange}
              progressed -> do_read_body(exchange, credit, read_deadline)
              true -> await_body(exchange, credit, read_deadline)
            end

          {:error, reason} ->
            {:error, reason, exchange}
        end

      {:error, status, reason} ->
        _ = update_body_retention(exchange, retained_bytes(exchange))
        {:error, {:request_error, status, reason}, exchange}
    end
  end

  defp decode_size(phase, buffer, _credit) when phase in [:chunk_size, :trailers] do
    case :binary.match(buffer, "\r\n") do
      {size, 2} -> size + 2
      :nomatch -> byte_size(buffer)
    end
  end

  defp decode_size(:chunk_crlf, buffer, _credit), do: min(2, byte_size(buffer))

  defp decode_size({kind, remaining}, buffer, credit) when kind in [:length, :chunk_data],
    do: min(byte_size(buffer), min(remaining, credit))

  defp decode_size(_, buffer, _credit), do: byte_size(buffer)

  defp await_body(exchange, credit, read_deadline) do
    timeout = read_remaining(read_deadline)
    size = read_size(exchange.body.phase, credit, exchange.limits.max_read_chunk)

    cond do
      timeout <= 0 ->
        wait_expired(exchange)

      byte_size(exchange.buffer) + size > exchange.limits.max_buffer_bytes ->
        {:error, :buffer_limit, exchange}

      true ->
        case reserve_body_retention(exchange, size) do
          :ok -> recv_body(exchange, size, credit, read_deadline)
          {:error, reason} -> {:error, reason, exchange}
        end
    end
  end

  defp recv_body(exchange, size, credit, read_deadline) do
    case recv_body_chunk(exchange.socket, size, read_deadline) do
      {:ok, chunk} ->
        exchange = %{exchange | buffer: exchange.buffer <> chunk}

        case update_body_retention(exchange, retained_bytes(exchange)) do
          :ok ->
            if byte_size(exchange.buffer) <= exchange.limits.max_buffer_bytes,
              do: do_read_body(exchange, credit, read_deadline),
              else: {:error, :buffer_limit, exchange}

          {:error, reason} ->
            {:error, reason, exchange}
        end

      {:error, reason} ->
        _ = update_body_retention(exchange, retained_bytes(exchange))

        if reason == :timeout,
          do: wait_expired(exchange),
          else: {:error, reason, exchange}
    end
  end

  defp recv_body_chunk(socket, size, read_deadline) do
    timeout = read_remaining(read_deadline)

    cond do
      timeout <= 0 ->
        {:error, :timeout}

      size == 1 ->
        Socket.recv(socket, 1, timeout)

      true ->
        # Exact-length reads must not hold an available producer prefix until
        # more DATA arrives. Probe smaller bounded pieces before waiting.
        case Socket.recv(socket, size, 0) do
          {:error, :timeout} -> recv_body_chunk(socket, div(size, 2), read_deadline)
          result -> result
        end
    end
  end

  defp read_remaining({deadline, wait}), do: min(wait, Gaoxy.Lifecycle.remaining(deadline))
  defp read_remaining(deadline), do: Gaoxy.Lifecycle.remaining(deadline)

  defp wait_expired(exchange) do
    if Gaoxy.Lifecycle.remaining(exchange.deadline) <= 0,
      do: {:error, :timeout, exchange},
      else: {:pending, exchange}
  end

  defp read_size({kind, remaining}, credit, limit) when kind in [:length, :chunk_data],
    do: max(1, min(remaining, min(credit, limit)))

  defp read_size(_, _, _), do: 1

  def send_bytes(exchange, bytes) do
    send_chunks(exchange, [bytes], Map.get(exchange.limits || %{}, :max_write_chunk, 16_384))
  end

  defp send_chunks(_, [], _), do: :ok

  defp send_chunks(exchange, pending, limit) do
    {chunk, size, rest} = take_chunk(pending, limit, [], 0)

    operation = make_ref()
    {write, deadline} = send_context(exchange)

    with :ok <- reserve_body_retention(exchange, size),
         :ok <-
           Admission.start_send_until(exchange.gate, exchange.lease, size, operation, deadline) do
      result = if size == 0, do: :ok, else: send_window(write, chunk)
      _ = Admission.finish_send_async(exchange.gate, exchange.lease, operation, result)

      case update_body_retention(exchange, retained_bytes(exchange)) do
        :ok ->
          case result do
            :ok -> send_chunks(exchange, rest, limit)
            error -> error
          end

        error ->
          defer_body_retention(exchange, retained_bytes(exchange))
          if result == :ok, do: error, else: result
      end
    end
  end

  # Funded writes do not request a new budget. Give the gate and the
  # socket one shared, finite write deadline, bounded by the request lifetime.
  defp send_context(%{body_window: %{kind: :write}} = exchange) do
    deadline = min(exchange.deadline, Gaoxy.Lifecycle.deadline(exchange.limits.write_timeout))
    {%{exchange | deadline: deadline}, deadline}
  end

  defp send_context(exchange), do: {exchange, operation_deadline(exchange)}

  defp send_window(%{deadline: deadline} = exchange, chunk)
       when is_integer(deadline) or deadline == :infinity do
    case Gaoxy.Lifecycle.remaining(deadline) do
      0 ->
        {:error, :timeout}

      remaining ->
        timeout = min(Map.get(exchange.limits, :write_timeout, 5_000), remaining)

        with :ok <-
               Socket.setopts(exchange.socket, send_timeout: timeout, send_timeout_close: true),
             do: Socket.send(exchange.socket, chunk)
    end
  end

  defp send_window(exchange, chunk), do: Socket.send(exchange.socket, chunk)

  @doc false
  def update_body_retention(%{body_window: %{kind: :prepaid}} = exchange, bytes) do
    # This path never mutates the ledger. Even an unexpected change to the
    # decoder's bounds must not grow the charge behind the receipt's back.
    cond do
      not body_window_owner?(exchange) -> {:error, :stale_generation}
      not Process.alive?(exchange.gate) -> {:error, :closed}
      Gaoxy.Lifecycle.remaining(exchange.deadline) == 0 -> {:error, :timeout}
      bytes > exchange.body_window.ceiling -> {:error, :byte_limit}
      true -> :ok
    end
  end

  def update_body_retention(exchange, bytes) do
    deadline = operation_deadline(exchange)

    cond do
      Gaoxy.Lifecycle.remaining(deadline) == 0 ->
        {:error, :timeout}

      body_window_owner?(exchange) ->
        if Process.alive?(exchange.gate) do
          ceiling = exchange.body_window.ceiling

          if bytes <= ceiling,
            do: :ok,
            else: update_accounting(exchange, window_accounting(exchange, bytes), deadline)
        else
          {:error, :closed}
        end

      true ->
        update_accounting(exchange, accounting(exchange, bytes), deadline)
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :closed}
  end

  # Plug owns these reservations only during one synchronous H1 body read.
  # Keep the entire promise temporary: a Safety sample must never forgive
  # unmaterialized headroom as an already-observed retained baseline.
  @body_window_bytes 262_144
  @max_read_ahead 1_048_576
  @body_window_rejections [
    :byte_limit,
    :memory_hard_limit,
    :system_memory_pressure,
    :safety_sample_unavailable,
    :paused,
    :draining
  ]

  @doc false
  def reserve_plug_body(exchange, remaining \\ 0)

  def reserve_plug_body(%{body_window: %{kind: :prepaid}} = exchange, _remaining) do
    with :ok <- update_body_retention(exchange, retained_bytes(exchange)), do: {:ok, exchange}
  end

  def reserve_plug_body(
        %{transport: nil, funding: funding, body_window: window} = exchange,
        remaining
      )
      when is_map(funding) and window != :disabled do
    # For a known-length read, also cover the final flatten on the first
    # reservation. Never size this promise from Content-Length alone. Larger
    # reads still grow incrementally, and no buffer is allocated here.
    headroom =
      case {window, exchange.body.phase} do
        {nil, {:length, left}} ->
          planned = min(@max_read_ahead, min(left, remaining))
          max(0, 2 * planned - exchange.adapter_body_bytes)

        _ ->
          0
      end

    bytes = retained_bytes(exchange) + headroom

    # Cover native backing/tail copies and framing retained between Plug pieces,
    # including one-byte reads of chunk lines/trailers. Exact inner reservations
    # still admit any obligation exceeding this bounded cushion before allocation.
    cushion =
      2 * exchange.limits.max_buffer_bytes +
        2 * Map.get(exchange.body.limits, :max_trailer_bytes, 8_192) +
        exchange.limits.max_read_chunk

    ceiling =
      max(
        funding.total,
        div(bytes + cushion + @body_window_bytes - 1, @body_window_bytes) *
          @body_window_bytes
      )

    cond do
      Gaoxy.Lifecycle.remaining(exchange.deadline) == 0 ->
        {:error, :timeout}

      body_window_owner?(exchange) and not Process.alive?(exchange.gate) ->
        {:error, :closed}

      body_window_owner?(exchange) and ceiling <= window.ceiling ->
        {:ok, exchange}

      true ->
        case update_accounting(
               exchange,
               window_accounting(exchange, ceiling),
               operation_deadline(exchange)
             ) do
          :ok ->
            {:ok, put_body_window(exchange, ceiling, :read)}

          {:error, reason} when reason in @body_window_rejections and headroom > 0 ->
            # Preserve the smaller incremental window under a tight budget.
            reserve_plug_body(exchange, 0)

          {:error, reason} when reason in @body_window_rejections ->
            # Optional headroom must not reject work that fits existing completion
            # credit or a tight limit. Fall back once per logical Plug read.
            reserve_plug_body(%{exchange | body_window: :disabled})

          error ->
            error
        end
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :closed}
  end

  def reserve_plug_body(exchange, _remaining) do
    case update_body_retention(exchange, retained_bytes(exchange)) do
      :ok -> {:ok, exchange}
      error -> error
    end
  end

  # Validate before entering the reservation/cleanup loop. A rejected
  # receipt owns nothing to release, even if the next read is larger or
  # would fall back to normal accounting for a short final chunk.
  @doc false
  def prepare_plug_body(
        %{body_window: nil, funding: %{read_receipt: {generation, baseline}}} = exchange,
        length
      ) do
    with {:ok, ^generation, matches} <- confirm_credit(exchange, generation, baseline) do
      if matches and prepaid_read?(exchange, length),
        do: {:ok, put_body_window(exchange, exchange.funding.total, :prepaid)},
        else: {:ok, exchange}
    end
  end

  def prepare_plug_body(exchange, _), do: {:ok, exchange}

  # A successful settlement establishes the exact retained/temporary split.
  # With an empty H1 buffer a fixed-length decoder never reads past its credit.
  # At each step the live prefix plus four copies of the current demand is
  # bounded by length + 3 * demand. Flattening needs at most twice the length.
  defp prepaid_read?(
         %{
           body: %{phase: {:length, left}},
           buffer: "",
           poll_buffer_bytes: 0,
           funding: %{read_receipt: {_, baseline}}
         } = exchange,
         length
       )
       when length > 0 and length <= @max_read_ahead and left >= length do
    retained = retained_bytes(exchange) - exchange.adapter_body_bytes
    demand = min(length, exchange.limits.max_read_chunk)
    required = max(2 * length, length + 3 * demand)

    baseline == accounting(exchange, retained) and
      exchange.funding.total - retained >= required and
      (not exchange.request.expect_continue or exchange.expect_sent)
  end

  defp prepaid_read?(_, _), do: false

  defp confirm_credit(exchange, expected, baseline) do
    timeout = min(exchange.limits.read_timeout, Gaoxy.Lifecycle.remaining(exchange.deadline))

    if timeout == 0,
      do: {:error, :timeout},
      else: Admission.confirm_credit(exchange.gate, exchange.lease, expected, baseline, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :closed}
  end

  @doc false
  def settle_plug_body(previous, %{transport: nil, funding: funding} = next)
      when is_map(funding) do
    baseline = accounting(next, retained_bytes(next))

    case {previous.body_window, Map.get(funding, :read_receipt)} do
      {%{kind: :prepaid}, {_, ^baseline}} ->
        with :ok <- update_body_retention(previous, baseline.retained_bytes), do: {:ok, next}

      _ ->
        with :ok <- update_body_retention(next, baseline.retained_bytes) do
          capture_read_credit(next, baseline)
        end
    end
  end

  def settle_plug_body(_, next) do
    with :ok <- update_body_retention(next, retained_bytes(next)), do: {:ok, next}
  end

  defp capture_read_credit(
         %{body: %{phase: {:length, _}}, buffer: "", poll_buffer_bytes: 0} = exchange,
         baseline
       ) do
    # Capturing the request identity after settlement is optional. Only the
    # next prepare call may authorize using this credit without a mutation.
    case confirm_credit(exchange, :capture, baseline) do
      {:ok, generation, true} ->
        {:ok,
         %{exchange | funding: Map.put(exchange.funding, :read_receipt, {generation, baseline})}}

      _ ->
        discard_read_credit(exchange)
    end
  end

  defp capture_read_credit(exchange, _), do: discard_read_credit(exchange)

  defp discard_read_credit(exchange),
    do: {:ok, %{exchange | funding: Map.delete(exchange.funding, :read_receipt)}}

  # H1 just settled the response head. Its temporary credit can cover
  # one write chunk, including a pread of those same bytes for send_file.
  # Keep the window inside the synchronous loop and out of later callbacks.
  @doc false
  def write_window(%{transport: nil, body_window: nil, funding: %{total: total}} = exchange) do
    if retained_bytes(exchange) + exchange.limits.max_write_chunk <= total,
      do: put_body_window(exchange, total, :write),
      else: exchange
  end

  def write_window(exchange), do: exchange

  @doc false
  def file_window(exchange), do: write_window(exchange)

  defp put_body_window(exchange, ceiling, kind) do
    window = %{
      kind: kind,
      owner: self(),
      gate: exchange.gate,
      lease: exchange.lease,
      ceiling: ceiling
    }

    %{exchange | body_window: window}
  end

  defp body_window_owner?(%{body_window: %{owner: owner, gate: gate, lease: lease}} = exchange),
    do: owner == self() and gate == exchange.gate and lease == exchange.lease

  defp body_window_owner?(_), do: false

  defp window_accounting(exchange, ceiling),
    do: %{accounting(exchange, 0) | temporary_bytes: ceiling, transport_bytes: ceiling}

  defp update_accounting(%{funding: nil} = exchange, bytes, deadline),
    do: Admission.update_until(exchange.gate, exchange.lease, bytes, make_ref(), deadline)

  defp update_accounting(exchange, accounting, deadline) do
    if accounting.transport_bytes <= exchange.funding.total,
      do:
        Admission.repartition_until(
          exchange.gate,
          exchange.lease,
          accounting,
          make_ref(),
          deadline
        ),
      else:
        Admission.update_until(exchange.gate, exchange.lease, accounting, make_ref(), deadline)
  end

  @doc false
  def settle_funding(%{funding: nil}), do: :ok
  def settle_funding(exchange), do: update_body_retention(exchange, retained_bytes(exchange))

  @doc false
  def fund(exchange, total, credit, memberships),
    do: %{exchange | funding: %{total: total, credit: credit, memberships: memberships}}

  @doc false
  def accounting(%{funding: nil}, retained), do: retained

  def accounting(%{funding: funding}, retained) do
    temporary = max(funding.total - retained, 0)

    %{
      retained_bytes: retained,
      temporary_bytes: temporary,
      transport_bytes: retained + temporary,
      websocket_bytes: 0,
      memberships: funding.memberships,
      pending_processes: 0
    }
  end

  @doc false
  def defer_body_retention(exchange, bytes) do
    deadline = Gaoxy.Lifecycle.deadline(50)

    request =
      :gen_server.send_request(
        exchange.gate,
        {if(exchange.funding, do: :repartition_until, else: :update_until), exchange.lease,
         accounting(exchange, bytes), make_ref(), deadline}
      )

    _ = :gen_server.receive_response(request, 0)
    :ok
  catch
    :exit, _ -> :ok
  end

  # Completion buffers have already been promised by the admitted protocol
  # lease. Spend that credit instead of asking again while the budget is under
  # pressure; genuinely larger obligations still require projected admission.
  @doc false
  def reserve_body_retention(exchange, extra) when is_integer(extra) and extra >= 0,
    do:
      update_body_retention(
        exchange,
        retained_bytes(exchange) +
          if(exchange.funding, do: extra, else: max(0, extra - completion_credit(exchange)))
      )

  defp completion_credit(%{transport: nil, protocol_bytes: bytes}) when bytes > 0, do: bytes

  defp completion_credit(%{transport: Gaoxy.HTTP.HTTP2.Transport} = exchange),
    do: min(exchange.protocol_bytes, 4 * exchange.limits.max_read_chunk + 65_536)

  defp completion_credit(_), do: 0

  defp operation_deadline(exchange) do
    deadline = exchange.deadline

    if is_integer(deadline),
      do: min(deadline, Gaoxy.Lifecycle.deadline(50)),
      else: Gaoxy.Lifecycle.deadline(50)
  end

  @doc false
  def retained_bytes(exchange) do
    headers = if exchange.request, do: 2 * exchange.request.head_bytes, else: 0

    trailers =
      case exchange.body do
        %{trailer_bytes: bytes} -> 2 * bytes
        _ -> 0
      end

    response_trailers = 2 * Enum.reduce(exchange.response_trailers, 0, &(byte_size(&1) + &2))

    max(byte_size(exchange.buffer), exchange.poll_buffer_bytes) + headers + trailers +
      response_trailers + exchange.route_bytes + exchange.protocol_bytes +
      exchange.adapter_body_bytes - if(exchange.funding, do: exchange.funding.credit, else: 0)
  end

  def body_complete?(%{request: %{body: :tunnel}}), do: false
  def body_complete?(%{body: :tunnel}), do: false
  def body_complete?(%{transport: nil, body: %{phase: :done}}), do: true
  def body_complete?(%{transport: nil}), do: false
  def body_complete?(%{transport: module} = exchange), do: module.body_complete?(exchange)

  def request_trailers(%{body: %{trailers: trailers}}), do: trailers
  def request_trailers(_), do: []

  def secure?(%{secure: secure}) when is_boolean(secure), do: secure
  def secure?(exchange), do: Socket.secure?(exchange.socket)

  def peer_data(exchange) do
    {address, port} = exchange.peer

    certificate =
      if exchange.transport == nil do
        case Socket.peercert(exchange.socket) do
          {:ok, cert} -> cert
          _ -> nil
        end
      else
        exchange.peer_cert
      end

    %{address: address, port: port, ssl_cert: certificate}
  end

  def sock_data(exchange) do
    {address, port} = exchange.local
    %{address: address, port: port}
  end

  def ssl_data(%{transport: Gaoxy.HTTP.HTTP2.Transport} = exchange) do
    case Gaoxy.HTTP.HTTP2.Transport.operation(exchange, :ssl_data) do
      {:ok, data} -> data
      {:error, _} -> nil
    end
  end

  def ssl_data(%{transport: module, ssl: ssl}) when not is_nil(module), do: ssl

  def ssl_data(exchange) do
    if secure?(exchange) do
      case Socket.connection_information(exchange.socket) do
        {:ok, data} -> data
        _ -> nil
      end
    end
  end

  def abort(%{transport: module} = exchange, reason) when not is_nil(module),
    do: module.abort(exchange, reason)

  def abort(exchange, _reason) do
    Socket.close(exchange.socket)
    {:ok, %{exchange | close: true}}
  end

  # Traverse application-owned iodata lazily. Never flatten an entire response
  # merely to split it again; only one admitted output window reaches the socket.
  defp take_chunk(rest, limit, acc, limit), do: {Enum.reverse(acc), limit, rest}
  defp take_chunk([], _, acc, size), do: {Enum.reverse(acc), size, []}
  defp take_chunk([[] | rest], limit, acc, size), do: take_chunk(rest, limit, acc, size)

  defp take_chunk([[head | tail] | rest], limit, acc, size),
    do: take_chunk([head, tail | rest], limit, acc, size)

  defp take_chunk([byte | rest], limit, acc, size) when is_integer(byte) and byte in 0..255,
    do: take_chunk(rest, limit, [byte | acc], size + 1)

  defp take_chunk([bytes | rest], limit, acc, size) when is_binary(bytes) do
    count = min(byte_size(bytes), limit - size)
    <<chunk::binary-size(^count), tail::binary>> = bytes
    next = if tail == "", do: rest, else: [tail | rest]
    take_chunk(next, limit, [chunk | acc], size + count)
  end
end
