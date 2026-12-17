-- 示例：按分区日查出条形码、upc商品名称（两列）
-- 请改成你真实的库表和字段名
SELECT
    barcode,
    upc_item_name
FROM dwd.dwd_taobao_branditeminfodto_allincr_merge_pt_1d
WHERE dt = '${ds_pt}'
;
