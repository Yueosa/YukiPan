-- 图床富元数据扩展: 自定义标题、备注说明、拍摄时间、像素宽高、星标精选。
-- 留空 title 时由前端自动回退展示 orig_name, 不影响公开外链地址。

ALTER TABLE image_refs
    ADD COLUMN IF NOT EXISTS title       TEXT NOT NULL DEFAULT '',
    ADD COLUMN IF NOT EXISTS description TEXT NOT NULL DEFAULT '',
    ADD COLUMN IF NOT EXISTS taken_at    TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS width       INTEGER,
    ADD COLUMN IF NOT EXISTS height      INTEGER,
    ADD COLUMN IF NOT EXISTS is_favorite BOOLEAN NOT NULL DEFAULT false;

CREATE INDEX IF NOT EXISTS image_refs_favorite_idx
    ON image_refs (is_favorite, created_at DESC);

CREATE INDEX IF NOT EXISTS image_refs_effective_time_idx
    ON image_refs ((COALESCE(taken_at, created_at)) DESC, id DESC);
