defmodule ExGAM.Failure do
  @moduledoc """
  An error in a Domain command, public proposal or notification delivery.

  `:operation` names the request or failing destination. A command error
  carries the original reason, including any uncertainty about an append.
  For asynchronous delivery, `notification` identifies the message that triggered
  the error. For a synchronous proposal callback, `result` preserves the exact
  proposal reply, including a committed result or an earlier command error.
  """

  @enforce_keys [:domain_ref, :stage, :operation, :reason]
  defstruct @enforce_keys ++ [:notification, :result]

  @type t :: %__MODULE__{
          domain_ref: String.t() | nil,
          stage: :command | :proposal | :delivery,
          operation: atom(),
          reason: term(),
          result: {:ok, ExGAM.Proposal.Result.t()} | {:error, term()} | nil,
          notification: ExGAM.Domain.Event.t() | t() | nil
        }
end
