-- 图床与标签查询高频路径索引 (加速相册封面子查询、按相册分页、按标签筛选)。
CREATE INDEX IF NOT EXISTS image_refs_album_created_idx
    ON image_refs (album_id, created_at DESC, id DESC);

CREATE INDEX IF NOT EXISTS image_tags_tag_id_idx
    ON image_tags (tag_id);
