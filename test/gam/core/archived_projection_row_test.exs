defmodule ExGAM.ArchivedProjectionRowTest do
  use ExUnit.Case, async: true

  alias ExGAM.Domain.Event.Metadata
  alias ExGAM.Domain.Projection.Rows

  # Written by the embedded Spectre GAM kernel and retained in PostgreSQL.
  @archived Base.decode64!(
              """
              U1BDVgEjAAAAKEVsaXhpci5TcGVjdHJlLkdBTS5Eb21haW4uRXZlbnQuTWV0YWRhdGEiAAAAAxMA
              AAAIYmF0Y2hfaWQSAAAAJDAxYTFlOTE1LTM0MzAtN2Q3Ni05MmVkLTA1ODkyN2UyMzY1YxMAAAAI
              cmV2aXNpb24QAAAAAjMyEwAAAAtyZWNvcmRlZF9hdBAAAAANMTc5NDkxMTg0MzI2Nw==
              """,
              ignore: :whitespace
            )

  test "the archive reader restores old tags while live rows keep their current encoding" do
    assert {:error, {:disallowed_canonical_struct, [], _}} = Rows.decode(@archived)

    assert {:ok, %Metadata{revision: 32, recorded_at: 1_794_911_843_267} = record} =
             Rows.decode_archived(@archived)

    assert {:ok, current} = Rows.encode(record)
    assert current != @archived
    assert {:ok, ^record} = Rows.decode(current)
    assert {:ok, ^record} = Rows.decode_archived(current)
    assert {:ok, ^current} = Rows.encode(record)
  end

  test "archive rows keep exact fields, known types and a single wire namespace" do
    unknown = :binary.replace(@archived, "Event.Metadata", "Event.UnknownX")
    assert {:error, {:disallowed_canonical_struct, [], _}} = Rows.decode_archived(unknown)
    invalid = :binary.replace(@archived, "batch_id", "revision")
    assert {:error, _} = Rows.decode_archived(invalid)
    assert {:error, {:trailing_canonical_bytes, 1}} = Rows.decode_archived(@archived <> <<0>>)

    {:ok, record} = Rows.decode_archived(@archived)
    {:ok, <<"SPCV", 1, current::binary>>} = Rows.encode(record)
    <<"SPCV", 1, old::binary>> = @archived

    assert {:ok, [^record, ^record]} =
             Rows.decode_archived(<<"SPCV", 1, 0x20, 2::32, old::binary, old::binary>>)

    for {first, second} <- [{old, current}, {current, old}] do
      assert {:error, {:disallowed_canonical_struct, _, _}} =
               Rows.decode_archived(<<"SPCV", 1, 0x20, 2::32, first::binary, second::binary>>)
    end
  end
end
