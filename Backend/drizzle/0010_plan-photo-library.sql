CREATE TABLE "plan_photos" (
	"id" uuid PRIMARY KEY NOT NULL,
	"owner_id" uuid NOT NULL,
	"trip_id" uuid NOT NULL,
	"item_id" uuid NOT NULL,
	"jpeg" text NOT NULL,
	"favorite_slot" integer,
	"created_at" timestamp with time zone DEFAULT now() NOT NULL,
	"updated_at" timestamp with time zone DEFAULT now() NOT NULL,
	"deleted_at" timestamp with time zone,
	CONSTRAINT "plan_photos_slot_check" CHECK ("plan_photos"."favorite_slot" between 1 and 3),
	CONSTRAINT "plan_photos_size_check" CHECK (octet_length("plan_photos"."jpeg") between 8 and 160000)
);
--> statement-breakpoint
ALTER TABLE "plan_photos" ADD CONSTRAINT "plan_photos_owner_id_profiles_id_fk" FOREIGN KEY ("owner_id") REFERENCES "public"."profiles"("id") ON DELETE cascade ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "plan_photos" ADD CONSTRAINT "plan_photos_trip_id_trips_id_fk" FOREIGN KEY ("trip_id") REFERENCES "public"."trips"("id") ON DELETE cascade ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "plan_photos" ADD CONSTRAINT "plan_photos_item_id_itinerary_items_id_fk" FOREIGN KEY ("item_id") REFERENCES "public"."itinerary_items"("id") ON DELETE cascade ON UPDATE no action;--> statement-breakpoint
CREATE INDEX "plan_photos_item_idx" ON "plan_photos" USING btree ("item_id");--> statement-breakpoint
CREATE UNIQUE INDEX "plan_photos_favorite_idx" ON "plan_photos" USING btree ("item_id","favorite_slot") WHERE "plan_photos"."deleted_at" is null;--> statement-breakpoint
-- Deterministic namespacing with RFC UUID version/variant bits, accepted by the API.
create function public.legacy_plan_photo_id(plan_id uuid, photo_id uuid) returns uuid
language sql immutable strict set search_path = '' as $$
  select (substr(h, 1, 12) || '4' || substr(h, 14, 3) || 'a' || substr(h, 18, 15))::uuid
  from (select md5(plan_id::text || ':' || photo_id::text) as h) hashes
$$;
revoke all on function public.legacy_plan_photo_id(uuid, uuid) from public;

-- Keep legacy clients functional while newer clients sync independent photos.
-- Namespace legacy UUIDs by plan, since old JSON only required per-plan uniqueness.
insert into public.plan_photos (id, owner_id, trip_id, item_id, jpeg, favorite_slot, created_at, updated_at, deleted_at)
select public.legacy_plan_photo_id(i.id, (p.photo->>'id')::uuid), i.owner_id, i.trip_id, i.id,
       p.photo->>'jpeg', p.position::integer, i.created_at, i.updated_at, i.deleted_at
from public.itinerary_items i,
     jsonb_array_elements(coalesce(i.photos_json, '[]')::jsonb) with ordinality p(photo, position);

create or replace function public.mirror_legacy_plan_photos() returns trigger
language plpgsql security definer set search_path = '' as $$
declare p jsonb; photo_id uuid; slot integer;
begin
  if tg_op = 'UPDATE' then
    if new.photos_json is not distinct from old.photos_json then return new; end if;
    update public.plan_photos set deleted_at = coalesce(deleted_at, statement_timestamp())
    where item_id = new.id and id in (
      select public.legacy_plan_photo_id(new.id, (v->>'id')::uuid)
      from jsonb_array_elements(coalesce(old.photos_json, '[]')::jsonb) v
    ) and id not in (
      select public.legacy_plan_photo_id(new.id, (v->>'id')::uuid)
      from jsonb_array_elements(coalesce(new.photos_json, '[]')::jsonb) v
    );
  end if;
  for p in select value from jsonb_array_elements(coalesce(new.photos_json, '[]')::jsonb) loop
    photo_id := public.legacy_plan_photo_id(new.id, (p->>'id')::uuid);
    select n into slot from generate_series(1, 3) n
    where not exists (select 1 from public.plan_photos where item_id = new.id and favorite_slot = n and deleted_at is null)
    order by n limit 1;
    insert into public.plan_photos(id, owner_id, trip_id, item_id, jpeg, favorite_slot)
    values (photo_id, new.owner_id, new.trip_id, new.id, p->>'jpeg', slot)
    on conflict (id) do update set jpeg = excluded.jpeg;
  end loop;
  return new;
end $$;
revoke all on function public.mirror_legacy_plan_photos() from public;
create trigger itinerary_items_mirror_photos after insert or update of photos_json on public.itinerary_items
for each row execute function public.mirror_legacy_plan_photos();

alter table public.plan_photos enable row level security;
grant select, insert, update, delete on public.plan_photos to moss_api;
create policy plan_photos_read on public.plan_photos for select to moss_api using (public.can_read_trip(trip_id));
create policy plan_photos_insert on public.plan_photos for insert to moss_api with check (public.can_edit_trip(trip_id));
create policy plan_photos_update on public.plan_photos for update to moss_api using (public.can_edit_trip(trip_id)) with check (public.can_edit_trip(trip_id));
create policy plan_photos_delete on public.plan_photos for delete to moss_api using (public.can_edit_trip(trip_id));

create or replace function public.guard_plan_photo() returns trigger
language plpgsql set search_path = '' as $$ begin
  if tg_op = 'UPDATE' and (new.item_id is distinct from old.item_id or new.trip_id is distinct from old.trip_id or new.owner_id is distinct from old.owner_id
     or (old.deleted_at is not null and new.deleted_at is null)) then
    raise exception using errcode = 'MX003', message = 'Photo identity or deletion cannot change';
  end if;
  -- Serialize parent moves/deletion against new attachment writes.
  perform 1 from public.itinerary_items i
  where i.id = new.item_id and i.trip_id = new.trip_id and i.owner_id = new.owner_id
    and (new.deleted_at is not null or i.deleted_at is null)
  for update;
  if not found then
    raise exception using errcode = 'MX003', message = 'Photo plan is unavailable';
  end if;
  return new;
end $$;
revoke all on function public.guard_plan_photo() from public;
create trigger plan_photos_guard before insert or update on public.plan_photos for each row execute function public.guard_plan_photo();
create trigger plan_photos_touch before update on public.plan_photos for each row execute function public.touch_updated_at();
create trigger recovery_before before insert or update or delete on public.plan_photos for each statement execute function public.guard_recoverable_mutation();
create constraint trigger recovery_commit after insert or update or delete on public.plan_photos deferrable initially deferred for each row execute function public.guard_recoverable_mutation();

-- Existing deployments already have the replication role and publication.
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'moss_sync') then
    grant select on public.plan_photos to moss_sync;
  end if;
  if exists (select 1 from pg_publication where pubname = 'powersync') then
    alter publication powersync add table public.plan_photos;
  end if;
end $$;

-- Reparenting a plan must never leave its attachments under another trip's ACL.
create or replace function public.guard_photo_plan_identity() returns trigger
language plpgsql set search_path = '' as $$ begin
  if (new.trip_id is distinct from old.trip_id or new.owner_id is distinct from old.owner_id)
     and exists (select 1 from public.plan_photos where item_id = old.id) then
    raise exception using errcode = 'MX003', message = 'A plan with photos cannot move between trips';
  end if;
  return new;
end $$;
revoke all on function public.guard_photo_plan_identity() from public;
create trigger itinerary_items_guard_photo_identity before update of trip_id, owner_id on public.itinerary_items
for each row execute function public.guard_photo_plan_identity();
