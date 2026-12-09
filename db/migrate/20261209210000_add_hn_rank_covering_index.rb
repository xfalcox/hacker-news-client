# frozen_string_literal: true

class AddHnRankCoveringIndex < ActiveRecord::Migration[8.0]
  disable_ddl_transaction!

  def up
    remove_index :post_custom_fields,
                 name: "idx_pcf_hn_rank",
                 algorithm: :concurrently,
                 if_exists: true
    add_index(
      :post_custom_fields,
      :post_id,
      include: [:value],
      where: "name = 'hn_rank'",
      name: "idx_pcf_hn_rank",
      algorithm: :concurrently,
    )
  end

  def down
    remove_index :post_custom_fields,
                 name: "idx_pcf_hn_rank",
                 algorithm: :concurrently,
                 if_exists: true
  end
end
