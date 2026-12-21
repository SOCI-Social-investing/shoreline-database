-- Cashback rates now keep their history: a rate that is replaced or removed is
-- switched off (is_active = false) and given an end date (effective_to), so a
-- past year's Cashback page still shows the rate that applied then. The app
-- reads "is_active or effective_to is not null" for that history.
--
-- Rates switched off before this have no end date. Give one to each that was
-- replaced: it ended the day the next rate for the same company (or the next
-- default rate) started. A rate that was removed with nothing after it keeps no
-- end date and stays hidden, because when it stopped applying is unknown.
update public.cashback_config c
set effective_to = greatest(
  c.effective_from,
  (select n.effective_from
   from public.cashback_config n
   where n.company_id is not distinct from c.company_id
     and n.created_at > c.created_at
   order by n.created_at
   limit 1)
)
where not c.is_active
  and c.effective_to is null
  and exists (
    select 1 from public.cashback_config n
    where n.company_id is not distinct from c.company_id
      and n.created_at > c.created_at
  );
