-- NOT NEEDED on production (bsatcoke_agents): checked 2026-11-19,
-- online_offers_ibfk_2 (link_extension) already has ON UPDATE CASCADE.
-- Kept only for a database created from the old table definition.
--
-- Lets users change their shop link (users.link_extension) while they have
-- offers. Without ON UPDATE CASCADE, MySQL refuses the change with
-- "Cannot delete or update a parent row: a foreign key constraint fails".
--
-- Run once, in this order. Back up the database first.

-- 1. Look at the current table. If the link_extension foreign key already
--    says ON UPDATE CASCADE, stop: nothing to do.
SHOW CREATE TABLE online_offers;

-- 2. Find the name of the foreign key on online_offers.link_extension.
SELECT CONSTRAINT_NAME
  FROM information_schema.KEY_COLUMN_USAGE
 WHERE TABLE_SCHEMA = DATABASE()
   AND TABLE_NAME = 'online_offers'
   AND COLUMN_NAME = 'link_extension'
   AND REFERENCED_TABLE_NAME = 'users';

-- 3. Replace it, as two separate statements. Put the name from step 2 in
--    place of online_offers_ibfk_2 (the usual automatic name) if it is
--    different. If step 2 returned no rows, skip 3a and run only 3b.
--    Paste only the SQL lines, not these comment lines: in a one-line
--    console, everything after "--" is ignored.

-- 3a.
ALTER TABLE online_offers DROP FOREIGN KEY online_offers_ibfk_2;

-- 3b.
ALTER TABLE online_offers ADD CONSTRAINT fk_online_offers_link_extension FOREIGN KEY (link_extension) REFERENCES users(link_extension) ON DELETE CASCADE ON UPDATE CASCADE;

-- If 3b fails with error 1452 ("Cannot add or update a child row"), some
-- offers point to a link no user has. List them:
--   SELECT o.id, o.user_id, o.link_extension, u.link_extension AS user_link
--     FROM online_offers o LEFT JOIN users u ON u.link_extension = o.link_extension
--    WHERE u.id IS NULL;
-- Move them to their owner's current link, then run 3b again:
--   UPDATE online_offers o JOIN users u ON u.id = o.user_id
--      SET o.link_extension = u.link_extension
--    WHERE o.link_extension NOT IN (SELECT link_extension FROM users WHERE link_extension IS NOT NULL);

-- 4. Check: the new constraint shows ON UPDATE CASCADE.
SHOW CREATE TABLE online_offers;
