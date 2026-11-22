-- 13_timeout_kick_numbers_ellipsis.sql
-- 1. A player whose turn times out 3 times in a row is removed from the story automatically
--    (only by the timer; a word or a manual skip resets their count). They can rejoin like anyone who left.
-- 2. Words: up to 4 punctuation marks before and after (so "Wait..." and ..."hello" work),
--    and numbers with separators ("4,000", "3.14"). Plain "4000" already worked.
-- Additive. Apply together with the matching client (older pages say "2 marks" in their hint but still work).

alter table public.game_players
  add column if not exists consecutive_timeouts int not null default 0,
  add column if not exists kicked_at timestamptz;

-- Timer skip. Same as before, plus the 3-timeouts rule.
create or replace function public._advance_game(p_game uuid)
 returns boolean language plpgsql security definer set search_path to 'public'
as $$
declare g public.games%rowtype; nxt uuid; n int; skips int; timeouts int;
begin
  select * into g from games
   where id = p_game and status = 'active' and turn_deadline < now()
   for update skip locked;
  if not found then return false; end if;
  nxt := _next_player(p_game, g.current_turn_user_id);
  if nxt is null then return false; end if;
  select count(*) into n from game_players where game_id = p_game and left_at is null;
  skips := g.consecutive_skips + 1;
  if skips >= 2 * n then
    update games set status = 'completed', completed_at = now(), consecutive_skips = skips
     where id = p_game;
    return true;
  end if;

  update game_players set consecutive_timeouts = consecutive_timeouts + 1
   where game_id = p_game and user_id = g.current_turn_user_id and left_at is null
   returning consecutive_timeouts into timeouts;
  if timeouts >= 3 and n > 1 then   -- never remove the last player
    update game_players set left_at = now(), kicked_at = now(), consecutive_timeouts = 0
     where game_id = p_game and user_id = g.current_turn_user_id;
  end if;

  update games
     set current_turn_user_id = nxt,
         turn_deadline = now() + make_interval(secs => turn_time_limit_seconds),
         consecutive_skips = skips
   where id = p_game;
  return true;
end $$;

-- Manual skip: also resets the player's timeout count (they're clearly around).
create or replace function public.skip_turn(p_game uuid)
 returns boolean language plpgsql security definer set search_path to 'public'
as $$
declare g public.games%rowtype; n int; skips int;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;

  select * into g from games where id = p_game for update;
  if not found or g.status <> 'active' then raise exception 'Game is not active'; end if;
  if g.current_turn_user_id is distinct from auth.uid() then raise exception 'Not your turn.'; end if;

  select count(*) into n from game_players where game_id = p_game and left_at is null;
  if n < 2 then raise exception 'There is no one to pass the turn to.'; end if;

  update game_players set consecutive_timeouts = 0 where game_id = p_game and user_id = auth.uid();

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

-- Rejoining (yourself, or being re-added) clears the removal and the count.
create or replace function public.rejoin_game(p_game uuid, p_user uuid default null)
 returns void language plpgsql security definer set search_path to 'public'
as $$
declare target uuid := coalesce(p_user, auth.uid());
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;

  if target <> auth.uid() and not exists (
    select 1 from game_players
     where game_id = p_game and user_id = auth.uid() and left_at is null
  ) then
    raise exception 'You are not in this game';
  end if;

  perform 1 from games where id = p_game and status = 'active' for update;
  if not found then raise exception 'This story is no longer active'; end if;

  update game_players
     set left_at = null, kicked_at = null, consecutive_timeouts = 0,
         archived_at = null,
         player_order = (select coalesce(max(player_order), -1) + 1
                           from game_players where game_id = p_game)
   where game_id = p_game and user_id = target and left_at is not null;
  if not found then raise exception 'That player has not left this game'; end if;
end $$;

-- Reopening a story gives everyone a fresh count.
create or replace function public.reopen_story(p_game uuid)
 returns void language plpgsql security definer set search_path to 'public'
as $$
declare g public.games%rowtype; last_author uuid; nxt uuid;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  if not exists (select 1 from game_players
                  where game_id = p_game and user_id = auth.uid() and left_at is null) then
    raise exception 'You are not an active player in this game';
  end if;

  select * into g from games where id = p_game for update;
  if not found or g.status <> 'completed' then
    raise exception 'Only a finished story can be reopened';
  end if;
  if g.completed_at is null or g.completed_at < now() - interval '24 hours' then
    raise exception 'This story finished more than 24 hours ago, so it can no longer be reopened';
  end if;

  select user_id into last_author from story_words where game_id = p_game order by word_order desc limit 1;
  nxt := coalesce(_next_player(p_game, last_author), auth.uid());

  update games
     set status = 'active', completed_at = null, consecutive_skips = 0,
         current_turn_user_id = nxt,
         turn_deadline = now() + make_interval(secs => turn_time_limit_seconds)
   where id = p_game;

  update game_players set archived_at = null, deleted_at = null, consecutive_timeouts = 0 where game_id = p_game;
end $$;

-- Word check: 0-4 marks before/after, 1-4 for a tail; digits may contain , or . between them.
-- A word also resets the author's timeout count.
create or replace function public.submit_word(p_game uuid, p_text text, p_bold boolean default false,
                                              p_italic boolean default false, p_break text default 'none')
 returns void language plpgsql security definer set search_path to 'public'
as $$
declare
  g public.games%rowtype;
  n int;
  prev_uid uuid;
  skipped boolean;
  brk text := coalesce(p_break, 'none');
  txt text;
  punct constant text := '.,!?;:"''()…—–';
  entry_re constant text := '^([' || punct || ']{1,4} )?[' || punct || ']{0,4}'
                         || '[[:alnum:]_](?:[[:alnum:]_''-]|(?<=[[:digit:]])[.,](?=[[:digit:]]))*'
                         || '[' || punct || ']{0,4}$';
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;

  -- same normalisation as the app: curly quotes -> straight, trim, collapse spaces
  txt := translate(coalesce(p_text, ''), '“”„‟‘’‚‛', '""""' || repeat(chr(39), 4));
  txt := regexp_replace(regexp_replace(txt, '^\s+|\s+$', '', 'g'), '\s+', ' ', 'g');
  if txt = '' or char_length(txt) > 50 or txt !~ entry_re then
    raise exception 'Use one word or number, with up to 4 punctuation marks before and 4 after (e.g. "Heavens!" or "Wait..."). To end the previous sentence, start with punctuation and a space (e.g. ". Then,").';
  end if;
  if brk not in ('none', 'line', 'para') then raise exception 'Invalid break'; end if;

  select current_turn_user_id into prev_uid from games where id = p_game;
  skipped := _advance_game(p_game);       -- catch an expired turn before deciding whose turn it is
  select * into g from games where id = p_game for update;
  if not found or g.status <> 'active' then raise exception 'Game is not active'; end if;
  if g.current_turn_user_id is distinct from auth.uid() then
    if skipped and prev_uid = auth.uid() then
      raise exception 'Your time ran out and the turn has passed to the next player.';
    end if;
    raise exception 'Not your turn.';
  end if;

  select count(*) into n from story_words where game_id = p_game;
  if n = 0 then                            -- first word: nothing to break from or attach to
    brk := 'none';
    if txt ~ ('^[' || punct || ']{1,4} ') then
      raise exception 'There''s no previous word to attach that punctuation to yet.';
    end if;
  end if;

  insert into story_words (game_id, user_id, word_text, word_order, bold, italic, break_before)
    values (p_game, auth.uid(), txt, n, coalesce(p_bold, false), coalesce(p_italic, false), brk);

  update game_players set consecutive_timeouts = 0 where game_id = p_game and user_id = auth.uid();

  update games
     set word_count = n + 1, consecutive_skips = 0,
         current_turn_user_id = coalesce(_next_player(p_game, auth.uid()), auth.uid()),
         turn_deadline = now() + make_interval(secs => turn_time_limit_seconds)
   where id = p_game;
end $$;
