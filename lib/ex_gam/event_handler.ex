defmodule ExGAM.EventHandler do
  @moduledoc """
  Receives live Domain events and errors on a trusted host boundary.

  Pass a unary function, a module implementing `handle_event/2`, or
  `{module, keyword_options}` as the Domain's `:event_handler`.
  Pattern match on `ExGAM.Domain.Event` and `ExGAM.Failure` to select actions.
  """

  alias ExGAM.Domain.Event
  alias ExGAM.Failure

  @type notification :: Event.t() | Failure.t()
  @type handler_fun :: (notification() -> term())
  @type handler :: handler_fun() | module() | {module(), keyword()}
  @doc """
  Handles one notification on the Domain's delivery worker.

  Return `{:error, reason}` to report a delivery failure. Any other normal
  return acknowledges the notification. A failing delivery is reported once
  to the configured handler, including when publication fails.
  """
  @callback handle_event(notification(), keyword()) :: term()
end
