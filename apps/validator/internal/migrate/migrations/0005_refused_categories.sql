-- The categories whose words a category refuses (ADR 0194): an answer that is an entry of one of them, and
-- none of this category's own, is wrong with no vote. A plant is no food.
--
-- The content load fills it from the "refuses" of data/categories/<id>.json. The default, no category, is what
-- an image from before this migration writes and all it needs: it doesn't know the column. The ids are checked
-- at the load, not by a foreign key (an array can't have one): a refused category that is retired later has no
-- words left, so it refuses nothing.
ALTER TABLE categories ADD COLUMN refuses text[] NOT NULL DEFAULT '{}';
