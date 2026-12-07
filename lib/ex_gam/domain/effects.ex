defmodule ExGAM.Domain.Effects do
  @moduledoc false

  use GenServer

  require Logger

  alias ExGAM.{Adapter, Failure}
  alias ExGAM.Domain.Event

  def configure(opts) do
    handler = Keyword.get(opts, :event_handler, Application.get_env(:ex_gam, :event_handler))
    pubsub = Keyword.get(opts, :pubsub, Application.get_env(:ex_gam, :pubsub))

    with {:ok, handler} <- handler(handler),
         {:ok, pubsub} <- pubsub(pubsub, opts[:domain_ref]) do
      {:ok,
       Enum.reject([event_handler: handler, pubsub: pubsub], fn {_key, dest} -> is_nil(dest) end)}
    end
  end

  defp handler(nil), do: {:ok, nil}
  defp handler(fun) when is_function(fun, 1), do: {:ok, fun}
  defp handler(module) when is_atom(module), do: handler({module, []})

  defp handler({module, opts}) do
    with true <- Keyword.keyword?(opts),
         :ok <- Adapter.validate(module, handle_event: 2) do
      {:ok, fn event -> module.handle_event(event, opts) end}
    else
      _ -> {:error, :invalid_event_handler}
    end
  end

  defp handler(_), do: {:error, :invalid_event_handler}

  defp pubsub(nil, _domain), do: {:ok, nil}

  defp pubsub(server, domain) when is_atom(server) and server not in [true, false],
    do: pubsub({server, "ex_gam:" <> domain}, domain)

  defp pubsub({server, topic}, domain) when is_atom(server) and server not in [nil, true, false],
    do: pubsub({Phoenix.PubSub, server, topic}, domain)

  defp pubsub({driver, server, topic}, _domain) when is_binary(topic) and byte_size(topic) > 0 do
    with :ok <- Adapter.validate(driver, broadcast: 3) do
      {:ok, fn event -> driver.broadcast(server, topic, event) end}
    end
  end

  defp pubsub(_, _domain), do: {:error, :invalid_pubsub}

  def start_link([]), do: {:ok, nil}

  def start_link(destinations) do
    # Public facade failures can reach this worker without passing a callback
    # result or a host-supplied error through the authority process.
    opts = if Process.whereis(ExGAM.Domain.Registry), do: [name: address(self())], else: []
    GenServer.start_link(__MODULE__, destinations, opts)
  end

  def report_proposal_failure(server, failure), do: GenServer.cast(address(server), failure)

  defp address(server), do: {:via, Registry, {ExGAM.Domain.Registry, {__MODULE__, server}}}

  @impl true
  def init(destinations), do: {:ok, destinations}

  def committed(nil, _, _, _, _), do: :ok

  def committed(worker, domain, receipt, payloads, recorded_at),
    do: GenServer.cast(worker, {:committed, domain, receipt, payloads, recorded_at})

  def failed(nil, _, _, _), do: :ok

  def failed(worker, domain, operation, reason) do
    failed(worker, %Failure{
      domain_ref: domain,
      stage: :command,
      operation: operation,
      reason: reason
    })
  end

  def failed(nil, _failure), do: :ok
  def failed(worker, %Failure{} = failure), do: GenServer.cast(worker, failure)

  @impl true
  def handle_cast({:committed, domain, receipt, payloads, recorded_at}, destinations) do
    payloads
    |> Enum.with_index()
    |> Enum.each(fn {payload, index} ->
      {:ok, event} =
        Event.decode_payload(
          payload,
          receipt.first_revision + index,
          receipt.batch_id,
          index,
          recorded_at
        )

      {:ok, notification} = Event.for_delivery(event, domain)
      deliver(destinations, notification)
    end)

    {:noreply, destinations}
  end

  def handle_cast(%Failure{} = failure, destinations) do
    deliver(destinations, failure)
    {:noreply, destinations}
  end

  defp deliver(destinations, notification) do
    failures =
      for {name, fun} <- destinations, {:error, reason} <- [invoke(fun, notification)] do
        %Failure{
          domain_ref: notification.domain_ref,
          stage: :delivery,
          operation: name,
          reason: reason,
          notification: notification
        }
      end

    for failure <- failures do
      Logger.warning("ExGAM notification delivery to #{failure.operation} failed")

      for {name, fun} <- destinations, name == :event_handler or name != failure.operation do
        invoke(fun, failure)
      end
    end

    :ok
  end

  def invoke(fun, notification) do
    case fun.(notification) do
      {:error, _} = error -> error
      _ -> :ok
    end
  rescue
    exception -> {:error, {:exception, exception.__struct__}}
  catch
    kind, _reason -> {:error, kind}
  end
end
