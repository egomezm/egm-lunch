-- Clears ALL Lunch Picker data (sessions, people, places, vetoes, rankings, reviews).
-- Tables, functions and permissions are kept; only the rows are removed. This cannot be undone.
-- Supabase will show a "destructive operation" warning for this script, which is expected.

truncate table
  public.lunch_reviews,
  public.lunch_ballots,
  public.lunch_vetoes,
  public.lunch_options,
  public.lunch_participants,
  public.lunch_sessions;
