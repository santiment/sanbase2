defmodule Sanbase.MimicHelpersTest do
  use Sanbase.DataCase, async: true

  alias Sanbase.MimicHelpers

  # Shaped like a real coupon so the type checker accepts the call
  @coupon %{duration: "once", percent_off: 10}

  # Sanbase.StripeApi is copied by Mimic (see Sanbase.MimicHelpers)
  test "with_stubs/2 applies the stubs only inside the function" do
    MimicHelpers.with_stubs([{Sanbase.StripeApi, [], [create_coupon: fn _ -> :inside end]}], fn ->
      assert Sanbase.StripeApi.create_coupon(@coupon) == :inside
    end)

    MimicHelpers.stub_mocks([{Sanbase.StripeApi, [], [create_coupon: fn _ -> :outer end]}])
    assert Sanbase.StripeApi.create_coupon(@coupon) == :outer

    # A nested scope restores the stub that was set before it, not the original
    MimicHelpers.with_stubs([{Sanbase.StripeApi, [], [create_coupon: fn _ -> :inner end]}], fn ->
      assert Sanbase.StripeApi.create_coupon(@coupon) == :inner
    end)

    assert Sanbase.StripeApi.create_coupon(@coupon) == :outer
  end

  test "after with_stubs/2 an unstubbed function runs its real implementation again" do
    MimicHelpers.with_stubs(
      [{Sanbase.Messaging.Discord, [], [encode!: fn _, _ -> "stub" end]}],
      fn ->
        assert Sanbase.Messaging.Discord.encode!("content", "title") == "stub"
      end
    )

    refute Sanbase.Messaging.Discord.encode!("content", "title") == "stub"
    assert MimicHelpers.called?(Sanbase.Messaging.Discord, :encode!, ["content", "title"])
  end
end
