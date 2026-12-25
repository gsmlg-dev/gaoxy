defmodule Gaoxy.Admission.Accounting do
  @moduledoc false

  @zero %{
    transport_bytes: 0,
    websocket_bytes: 0,
    retained_bytes: 0,
    temporary_bytes: 0,
    usage: 0
  }

  def empty, do: @zero

  def categories(%{accounting: accounting}),
    do: Map.take(accounting, [:transport_bytes, :websocket_bytes])

  def categories(%{transport_bytes: transport, websocket_bytes: websocket}),
    do: %{transport_bytes: transport, websocket_bytes: websocket}

  def categories(%{bytes: bytes}), do: %{transport_bytes: bytes, websocket_bytes: 0}

  def repartition(%{accounting: previous} = lease, input) when is_map(input) do
    with {:ok, replacement} <- replace(lease, Map.merge(previous, input)),
         :ok <- Gaoxy.ResourceBudget.validate_repartition(previous, replacement.accounting),
         do: {:ok, replacement}
  end

  def repartition(_, _), do: {:error, :invalid_repartition}

  def replace(lease, input) do
    previous =
      Map.get(
        lease,
        :accounting,
        Map.merge(categories(lease), %{temporary_bytes: 0, memberships: %{}, pending_processes: 0})
      )

    input =
      cond do
        is_integer(input) and input >= 0 ->
          previous
          |> Map.put(:transport_bytes, input)
          |> Map.put(:retained_bytes, input + previous.websocket_bytes - previous.temporary_bytes)

        is_map(input) and Map.keys(input) -- [:transport_bytes, :websocket_bytes] == [] and
          Map.has_key?(input, :transport_bytes) and Map.has_key?(input, :websocket_bytes) ->
          previous
          |> Map.merge(input)
          |> Map.put(
            :retained_bytes,
            input.transport_bytes + input.websocket_bytes - previous.temporary_bytes
          )

        true ->
          input
      end

    with {:ok, accounting} <- Gaoxy.ResourceBudget.normalize_accounting(input) do
      replacement =
        Map.merge(lease, %{
          bytes: accounting.retained_bytes + accounting.temporary_bytes,
          accounting: accounting
        })

      replacement =
        if is_map(input) and
             (accounting.websocket_bytes > 0 or Map.has_key?(lease, :websocket_bytes)),
           do: Map.merge(replacement, Map.take(accounting, [:transport_bytes, :websocket_bytes])),
           else: replacement

      {:ok, replacement}
    else
      _ -> {:error, :byte_limit}
    end
  end

  def totals(leases, cleanups) do
    leases
    |> Enum.reduce(empty(), fn {_, row}, totals -> add(totals, row) end)
    |> then(&Enum.reduce(cleanups, &1, fn {_, row}, totals -> add(totals, row) end))
  end

  def add(totals, row), do: change(totals, row, 1)
  def remove(totals, row), do: change(totals, row, -1)

  def replace_total(totals, old, replacement) do
    totals
    |> remove(old)
    |> add(replacement)
  end

  defp change(totals, row, sign) do
    categories = categories(row)
    # Scalar legacy rows have no temporary classification. Guardian rows use
    # their original accounting until receipt AND actual terminal completion.
    ownership = Map.get(row, :accounting, %{retained_bytes: row.bytes, temporary_bytes: 0})

    %{
      transport_bytes: totals.transport_bytes + sign * categories.transport_bytes,
      websocket_bytes: totals.websocket_bytes + sign * categories.websocket_bytes,
      retained_bytes: totals.retained_bytes + sign * ownership.retained_bytes,
      temporary_bytes: totals.temporary_bytes + sign * ownership.temporary_bytes,
      usage: totals.usage + sign * (ownership.retained_bytes + ownership.temporary_bytes)
    }
  end

  def validate(leases, cleanups, old, replacement, max_bytes) do
    validate_total(totals(leases, cleanups), old, replacement, max_bytes)
  end

  def validate_total(totals, old, replacement, max_bytes) do
    old = categories(old)
    replacement = categories(replacement)
    transport = totals.transport_bytes - old.transport_bytes + replacement.transport_bytes

    if transport >= 0 and transport <= max_bytes,
      do: :ok,
      else: {:error, :byte_limit}
  end
end
