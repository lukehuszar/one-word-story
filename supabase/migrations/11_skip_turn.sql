-- 11_skip_turn.sql  ADDITIVE. Lets the current player pass their turn.

-- The current player passes: same effect as their timer running out, so it counts toward
-- the two-quiet-rounds rule. Returns true if this skip ended the story.
create or replace function public.skip_turn(p_game uuid) returns boolean
language plpgsql security definer set search_path = public
as $$
declare g public.games%rowtype; n int; skips int;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;

  select * into g from games where id = p_game for update;
  if not found or g.status <> 'active' then raise exception 'Game is not active'; end if;
  if g.current_turn_user_id is distinct from auth.uid() then raise exception 'Not your turn.'; end if;

  select count(*) into n from game_players where game_id = p_game and left_at is null;
  if n < 2 then raise exception 'There is no one to pass the turn to.'; end if;

  skips := g.consecutive_skips + 1;
  if skips >= 2 * n then
    update games set status = 'completed', completed_at = now(), consecutive_skips = skips
     where id = p_game;
    return true;
  end if;

  update games
     set current_turn_user_id = _next_player(p_game, auth.uid()),
         turn_deadline = now() + make_interval(secs => turn_time_limit_seconds),
         consecutive_skips = skips
   where id = p_game;
  return false;
end $$;

revoke all on function public.skip_turn(uuid) from public, anon, authenticated;
grant execute on function public.skip_turn(uuid) to authenticated;
