-- 14_player_colors.sql  Each player gets a colour (an index into the app's palette of 10) when they join a story.
-- New players take the lowest colour nobody in that story has (players who left keep theirs, so a rejoin
-- keeps the same colour). Past 10 players the colours repeat. Existing stories are filled in by turn order.
-- Additive: the old app ignores the column.

alter table public.game_players add column if not exists color_idx smallint;

update public.game_players gp
   set color_idx = (s.rn - 1) % 10
  from (select game_id, user_id,
               row_number() over (partition by game_id order by player_order) as rn
          from public.game_players) s
 where gp.game_id = s.game_id and gp.user_id = s.user_id and gp.color_idx is null;

create or replace function public._assign_player_color()
 returns trigger language plpgsql security definer set search_path to 'public'
as $$
begin
  if new.color_idx is null then
    select coalesce(
             (select min(k) from generate_series(0, 9) k
               where k not in (select color_idx from game_players
                                where game_id = new.game_id and color_idx is not null)),
             (select count(*) % 10 from game_players where game_id = new.game_id))
      into new.color_idx;
  end if;
  return new;
end $$;

revoke all on function public._assign_player_color() from public, anon, authenticated;

drop trigger if exists game_players_color on public.game_players;
create trigger game_players_color before insert on public.game_players
  for each row execute function public._assign_player_color();
