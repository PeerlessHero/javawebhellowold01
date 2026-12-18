-- 示例：按分区日查出条形码、upc商品名称（两列）
-- ${data_date} 由第二参数前 8 位转成 YYYY-MM-DD，例如 20261215 → 2026-12-15
-- 请改成你真实的库表和字段名
SELECT
    barcode,
    upc_item_name
FROM dwd.dwd_taobao_branditeminfodto_allincr_merge_pt_1d
WHERE dt = '${data_date}'
;
