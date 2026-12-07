-- The age category of a user, from a phone platform's age signal (Google Play Age Signals, Apple Declared Age
-- Range) or set by an operator. Only the category is kept: never a birth date or an age band. The Terms allow only
-- adults; the API refuses uploads and localization for 'minor'. No row means 'unknown'.
CREATE TABLE auth.user_age_signals(
  user_id uuid
    PRIMARY KEY
    REFERENCES auth.users(id)
    ON DELETE CASCADE,
  category text
    NOT NULL
    CONSTRAINT user_age_signals_category_check CHECK (category IN ('adult', 'minor', 'unknown')),
  source text
    NOT NULL
    CONSTRAINT user_age_signals_source_check
      CHECK (source IN ('google_play_age_signals', 'apple_declared_age_range', 'admin')),
  recorded_at timestamptz
    NOT NULL
    DEFAULT now()
);
