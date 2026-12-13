-- 相册富元数据：简介、自定义封面指向与排序权重。
ALTER TABLE albums
    ADD COLUMN IF NOT EXISTS description TEXT NOT NULL DEFAULT '',
    ADD COLUMN IF NOT EXISTS cover_image_id UUID REFERENCES image_refs(id) ON DELETE SET NULL,
    ADD COLUMN IF NOT EXISTS sort_order INT NOT NULL DEFAULT 0;
