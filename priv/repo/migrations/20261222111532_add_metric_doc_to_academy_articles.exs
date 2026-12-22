defmodule Sanbase.Repo.Migrations.AddMetricDocToAcademyArticles do
  use Ecto.Migration

  def change do
    alter table(:academy_articles) do
      add(:metric_doc, :map)
      add(:metric_doc_version, :integer)
      add(:content_updated_at, :utc_datetime)
    end
  end
end
