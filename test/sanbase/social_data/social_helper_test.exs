defmodule Sanbase.SocialHelperTest do
  use SanbaseWeb.ConnCase, async: true
  alias Sanbase.SocialData.SocialHelper

  describe "split_by_source/1" do
    test "splits the slug accordingly" do
      assert SocialHelper.split_by_source("sentiment_weighted_twitter") ==
               {"sentiment_weighted", "twitter"}
    end
  end

  describe "social_metrics_selector_handler/1" do
    test "with existing slug: success" do
      # Name and slug are equal, so the query lists them once
      slug = Sanbase.Factory.unique_str("santiment")
      Sanbase.Factory.insert(:project, %{ticker: "SAN", name: slug, slug: slug})

      assert SocialHelper.social_metrics_selector_handler(%{slug: slug}) ==
               {:ok, "search_text", ~s/"san" OR "#{slug}"/}
    end

    test "with text: success" do
      assert SocialHelper.social_metrics_selector_handler(%{text: "santiment"}) ==
               {:ok, "search_text", "santiment"}
    end

    test "with text containing a comma: error" do
      assert SocialHelper.social_metrics_selector_handler(%{text: "btc 100,000"}) ==
               {:error, "The search text must not contain commas."}
    end

    test "with founders: success" do
      assert SocialHelper.social_metrics_selector_handler(%{founders: ["vitalik", "satoshi"]}) ==
               {:ok, "founders", "vitalik,satoshi"}
    end

    test "with false argument" do
      assert SocialHelper.social_metrics_selector_handler("santiment") ==
               {:error, "Invalid argument please input a slug or search_text"}
    end
  end
end
