-- 12_undo_15_seconds.sql  Shortens the undo window to 15 seconds (20 s server-side for latency).
-- Apply when the matching client goes live: an older page still counts down from 30 and would get this error after 20 s.

create or replace function public.undo_last_word(p_game uuid)
 returns jsonb language plpgsql security definer set search_path to 'public'
as $$
declare g public.games%rowtype; w public.story_words%rowtype;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;

  select * into g from games where id = p_game for update;
  if not found or g.status <> 'active' then raise exception 'You can only undo in an active game.'; end if;

  if not exists (
    select 1 from game_players where game_id = p_game and user_id = auth.uid() and left_at is null
  ) then
    raise exception 'You are not an active player in this game';
  end if;

  select * into w from story_words where game_id = p_game order by word_order desc limit 1;
  if not found or w.user_id <> auth.uid() then
    raise exception 'Only the most recent word can be undone, and only by its author.';
  end if;
  if w.created_at < now() - interval '20 seconds' then
    raise exception 'The 15-second undo window has passed.';
  end if;

  delete from story_words where id = w.id;

  update games
     set word_count = (select count(*) from story_words where game_id = p_game),
         consecutive_skips = 0,
         current_turn_user_id = auth.uid(),
         turn_deadline = now() + make_interval(secs => g.turn_time_limit_seconds)
   where id = p_game;

  return jsonb_build_object(
    'word_text', w.word_text, 'bold', w.bold, 'italic', w.italic, 'break_before', w.break_before);
end $$;
