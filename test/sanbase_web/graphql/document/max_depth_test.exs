defmodule SanbaseWeb.Graphql.Phase.Document.Validation.MaxDepthTest do
  use SanbaseWeb.ConnCase, async: true

  @max_depth 15

  # Build an introspection query whose selection nesting is exactly `depth`.
  # Shape: { __schema { types { fields { type { ofType { ... { name } } } } } } }
  # Top-level `__schema` counts as depth 1; every nested field adds 1; the leaf
  # scalar `name` ends at `depth`.
  defp nested_query(depth) when depth >= 2 do
    # 4 levels before the ofType chain: __schema, types, fields, type
    # then `depth - 4 - 1` ofType wrappers, then `name` as the scalar at `depth`.
    of_type_levels = depth - 5
    opens = String.duplicate("ofType { ", of_type_levels)
    closes = String.duplicate(" }", of_type_levels)

    """
    query {
      __schema {
        types {
          fields {
            type {
              #{opens}name#{closes}
            }
          }
        }
      }
    }
    """
  end

  # Same shape as `nested_query/1` but the inner chain lives inside a named
  # fragment, so the walker must resolve the spread to measure true depth.
  # Before the fix, the spread was treated as a leaf and this query was
  # mis-measured as depth 2.
  defp fragment_query(depth) when depth >= 2 do
    of_type_levels = depth - 5
    opens = String.duplicate("ofType { ", of_type_levels)
    closes = String.duplicate(" }", of_type_levels)

    """
    query {
      __schema {
        ...SchemaFrag
      }
    }

    fragment SchemaFrag on __Schema {
      types {
        fields {
          type {
            #{opens}name#{closes}
          }
        }
      }
    }
    """
  end

  test "query at max depth is accepted by the depth phase", %{conn: conn} do
    conn = post(conn, "/graphql", %{"query" => nested_query(@max_depth)})
    errors = json_response(conn, 200)["errors"] || []

    refute Enum.any?(errors, &String.contains?(&1["message"] || "", "maximum nesting depth"))
  end

  test "query exceeding max depth is rejected", %{conn: conn} do
    conn = post(conn, "/graphql", %{"query" => nested_query(@max_depth + 1)})

    assert %{"errors" => errors} = json_response(conn, 200)
    assert Enum.any?(errors, &String.contains?(&1["message"], "maximum nesting depth of 15"))
  end

  test "named fragment spread cannot bypass the depth cap", %{conn: conn} do
    conn = post(conn, "/graphql", %{"query" => fragment_query(@max_depth + 1)})

    assert %{"errors" => errors} = json_response(conn, 200)
    assert Enum.any?(errors, &String.contains?(&1["message"], "maximum nesting depth of 15"))
  end

  describe "fragments spread more than once" do
    alias Absinthe.Blueprint
    alias Absinthe.Blueprint.Document.Field
    alias Absinthe.Blueprint.Document.Fragment
    alias Absinthe.Blueprint.Document.Operation
    alias SanbaseWeb.Graphql.Phase.Document.Validation.MaxDepth

    # A chain of `depth` nested fields
    defp nested_fields(1), do: [%Field{name: "name"}]
    defp nested_fields(depth), do: [%Field{name: "ofType", selections: nested_fields(depth - 1)}]

    defp blueprint(selections, fragments) do
      %Blueprint{
        fragments: fragments,
        operations: [%Operation{name: nil, type: :query, selections: selections}]
      }
    end

    defp depth_error?(blueprint) do
      {:ok, blueprint} = MaxDepth.run(blueprint, [])

      Enum.any?(blueprint.errors, &(&1.phase == MaxDepth))
    end

    test "the walker does not repeat the work for every spread" do
      # Walking every spread separately doubles the work at each of the 60 levels
      fragments =
        for i <- 1..60 do
          %Fragment.Named{
            name: "f#{i}",
            type_condition: nil,
            selections: [%Fragment.Spread{name: "f#{i + 1}"}, %Fragment.Spread{name: "f#{i + 1}"}]
          }
        end

      last = %Fragment.Named{name: "f61", type_condition: nil, selections: nested_fields(3)}

      refute depth_error?(blueprint([%Fragment.Spread{name: "f1"}], [last | fragments]))
    end

    test "the depth of a fragment is added to the depth of every place it is spread at" do
      fragment = %Fragment.Named{
        name: "f",
        type_condition: nil,
        selections: nested_fields(@max_depth - 1)
      }

      at_top_level = %Fragment.Spread{name: "f"}

      two_levels_down = %Field{
        name: "a",
        selections: [%Field{name: "b", selections: [at_top_level]}]
      }

      refute depth_error?(blueprint([at_top_level], [fragment]))
      assert depth_error?(blueprint([two_levels_down], [fragment]))
      assert depth_error?(blueprint([at_top_level, two_levels_down], [fragment]))
      assert depth_error?(blueprint([two_levels_down, at_top_level], [fragment]))
    end
  end

  test "cyclic fragment graph terminates without stack overflow", %{conn: conn} do
    # F1 -> F2 -> F1 with finite inline nesting in each. The walker must mark
    # visited fragments; otherwise this recurses until the process dies.
    query = """
    query {
      __schema {
        ...F1
      }
    }

    fragment F1 on __Schema {
      types {
        ...F2
      }
    }

    fragment F2 on __Type {
      fields {
        type {
          ...F1
        }
      }
    }
    """

    # Must return a response at all (no timeout / crash). We don't assert on
    # accept vs reject — only that the phase terminates.
    conn = post(conn, "/graphql", %{"query" => query})
    assert is_map(json_response(conn, 200))
  end
end
