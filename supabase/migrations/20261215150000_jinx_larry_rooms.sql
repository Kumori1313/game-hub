BEGIN;

-- Don't Jinx Larry: a 3 to 6 player word-matching party game. The hub owns
-- identity, lobbies, codes, seats and Start. The server owns the game: question
-- and Larry selection, answers, timers and scoring, and every browser only ever
-- receives its own view. Stays playable=false until the game is released.
INSERT INTO public.game_catalog(id,name,min_players,capacity,playable,contract_version,launch_path)
VALUES ('jinx-larry','Don''t Jinx Larry',3,6,false,2,'/jinx-larry/');

SET local check_function_bodies = off;

-- Question bank (seeded below from the game repository's data/questions.json).
CREATE TABLE "game_private"."jinx_questions" (
  "id"           text     NOT NULL,
  "category"     text     NOT NULL,
  "tier"         text     NOT NULL,
  "prompt"       text     NOT NULL,
  "answer_count" smallint NOT NULL,
  CONSTRAINT "jinx_questions_pkey" PRIMARY KEY (id),
  CONSTRAINT "jinx_questions_tier_check" CHECK (tier IN ('easy','medium','hard','coin'))
);

-- One row per accepted spelling, all normalized. `canonical` is the word that
-- counts for matching; `alias` is what a player may type.
CREATE TABLE "game_private"."jinx_answers" (
  "question_id" text NOT NULL,
  "canonical"   text NOT NULL,
  "alias"       text NOT NULL,
  CONSTRAINT "jinx_answers_pkey" PRIMARY KEY (question_id, alias),
  CONSTRAINT "jinx_answers_question_fkey" FOREIGN KEY (question_id) REFERENCES game_private.jinx_questions(id) ON DELETE CASCADE
);
CREATE INDEX "jinx_answers_canonical_idx" ON game_private.jinx_answers (question_id, canonical);

-- Scoring constants (seeded from src/shared/constants.ts).
CREATE TABLE "game_private"."jinx_scoring" (
  "tier"    text     NOT NULL,
  "larry"   smallint NOT NULL,
  "avoider" smallint NOT NULL,
  CONSTRAINT "jinx_scoring_pkey" PRIMARY KEY (tier),
  CONSTRAINT "jinx_scoring_tier_check" CHECK (tier IN ('easy','medium','hard','coin')),
  CONSTRAINT "jinx_scoring_points_check" CHECK (larry >= 0 AND avoider >= 0)
);
CREATE TABLE "game_private"."jinx_rules" (
  "key"   text    NOT NULL,
  "value" integer NOT NULL,
  CONSTRAINT "jinx_rules_pkey" PRIMARY KEY (key)
);

-- Host-chosen settings for a waiting lobby. Copied into the match at Start.
CREATE TABLE "game_private"."jinx_settings" (
  "lobby_id"   uuid     NOT NULL,
  "rounds"     smallint NOT NULL DEFAULT 5,
  "questions"  smallint NOT NULL DEFAULT 3,
  "difficulty" text     NOT NULL DEFAULT 'ramp',
  "seconds"    smallint NOT NULL DEFAULT 20,
  "mode"       text     NOT NULL DEFAULT 'standard',
  CONSTRAINT "jinx_settings_pkey" PRIMARY KEY (lobby_id),
  CONSTRAINT "jinx_settings_lobby_fkey" FOREIGN KEY (lobby_id) REFERENCES game_private.lobbies(id) ON DELETE CASCADE,
  CONSTRAINT "jinx_settings_rounds_check" CHECK (rounds IN (5,10,15)),
  CONSTRAINT "jinx_settings_questions_check" CHECK (questions IN (3,4,5)),
  CONSTRAINT "jinx_settings_difficulty_check" CHECK (difficulty IN ('easy','medium','hard','coin','ramp','chaos')),
  CONSTRAINT "jinx_settings_seconds_check" CHECK (seconds IN (10,20,30)),
  CONSTRAINT "jinx_settings_mode_check" CHECK (mode IN ('standard','mystery'))
);

-- One match per lobby. `rev` changes whenever the phase, round or question
-- changes (not when someone locks in an answer), so a submit that was composed
-- before a phase change is recognised as stale and never replayed.
CREATE TABLE "game_private"."jinx_matches" (
  "lobby_id"      uuid        NOT NULL,
  "match_id"      uuid        NOT NULL DEFAULT gen_random_uuid(),
  "rev"           integer     NOT NULL DEFAULT 0,
  "rounds"        smallint    NOT NULL,
  "qpr"           smallint    NOT NULL,
  "difficulty"    text        NOT NULL,
  "seconds"       smallint    NOT NULL,
  "mode"          text        NOT NULL,
  "phase"         text        NOT NULL,
  "phase_ends_at" timestamptz,
  "round"         smallint    NOT NULL DEFAULT 1,
  "qidx"          smallint    NOT NULL DEFAULT 1,
  "larry_seat"    smallint,
  "prev_larry"    smallint,
  "round_qs"      text[]      NOT NULL DEFAULT '{}',
  "used"          text[]      NOT NULL DEFAULT '{}',
  "restarts"      smallint    NOT NULL DEFAULT 0,
  "winners"       smallint[]  NOT NULL DEFAULT '{}',
  "awards"        jsonb,
  CONSTRAINT "jinx_matches_pkey" PRIMARY KEY (lobby_id),
  CONSTRAINT "jinx_matches_lobby_fkey" FOREIGN KEY (lobby_id) REFERENCES game_private.lobbies(id) ON DELETE CASCADE,
  CONSTRAINT "jinx_matches_phase_check" CHECK (phase IN ('intro','question','reveal','round_end','finished')),
  CONSTRAINT "jinx_matches_mode_check" CHECK (mode IN ('standard','mystery'))
);

-- Seats of the match. A player who leaves stays here (inactive) so their score
-- stays on the board. r_* hold the current round's points until the round ends,
-- so a cancelled round gives no points to anyone.
CREATE TABLE "game_private"."jinx_players" (
  "lobby_id" uuid     NOT NULL,
  "seat"     smallint NOT NULL,
  "user_id"  uuid     NOT NULL,
  "name"     text     NOT NULL,
  "active"   boolean  NOT NULL DEFAULT true,
  "score"    integer  NOT NULL DEFAULT 0,
  "as_larry" integer  NOT NULL DEFAULT 0,
  "jinxed"   integer  NOT NULL DEFAULT 0,
  "lone"     integer  NOT NULL DEFAULT 0,
  "r_score"  integer  NOT NULL DEFAULT 0,
  "r_larry"  integer  NOT NULL DEFAULT 0,
  "r_jinxed" integer  NOT NULL DEFAULT 0,
  "r_lone"   integer  NOT NULL DEFAULT 0,
  CONSTRAINT "jinx_players_pkey" PRIMARY KEY (lobby_id, seat),
  CONSTRAINT "jinx_players_match_fkey" FOREIGN KEY (lobby_id) REFERENCES game_private.jinx_matches(lobby_id) ON DELETE CASCADE
);

-- Locked answers. No browser grants: nobody reads another player's answer
-- before the server reveals the question.
CREATE TABLE "game_private"."jinx_submissions" (
  "lobby_id"   uuid        NOT NULL,
  "round"      smallint    NOT NULL,
  "qidx"       smallint    NOT NULL,
  "seat"       smallint    NOT NULL,
  "canonical"  text        NOT NULL,
  "typed"      text        NOT NULL,
  "created_at" timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT "jinx_submissions_pkey" PRIMARY KEY (lobby_id, round, qidx, seat),
  CONSTRAINT "jinx_submissions_player_fkey" FOREIGN KEY (lobby_id, seat) REFERENCES game_private.jinx_players(lobby_id, seat) ON DELETE CASCADE
);

-- The scored outcome of each revealed question.
CREATE TABLE "game_private"."jinx_results" (
  "lobby_id"    uuid     NOT NULL,
  "round"       smallint NOT NULL,
  "qidx"        smallint NOT NULL,
  "question_id" text     NOT NULL,
  "tier"        text     NOT NULL,
  "larry_seat"  smallint NOT NULL,
  "voided"      boolean  NOT NULL,
  "larry_word"  text,
  "answers"     jsonb    NOT NULL DEFAULT '{}',
  "deltas"      jsonb    NOT NULL DEFAULT '{}',
  "jinxed"      jsonb    NOT NULL DEFAULT '[]',
  "lone"        jsonb    NOT NULL DEFAULT '[]',
  CONSTRAINT "jinx_results_pkey" PRIMARY KEY (lobby_id, round, qidx),
  CONSTRAINT "jinx_results_match_fkey" FOREIGN KEY (lobby_id) REFERENCES game_private.jinx_matches(lobby_id) ON DELETE CASCADE
);

ALTER TABLE "game_private"."jinx_questions"   ENABLE ROW LEVEL SECURITY;
ALTER TABLE "game_private"."jinx_answers"     ENABLE ROW LEVEL SECURITY;
ALTER TABLE "game_private"."jinx_scoring"     ENABLE ROW LEVEL SECURITY;
ALTER TABLE "game_private"."jinx_rules"       ENABLE ROW LEVEL SECURITY;
ALTER TABLE "game_private"."jinx_settings"    ENABLE ROW LEVEL SECURITY;
ALTER TABLE "game_private"."jinx_matches"     ENABLE ROW LEVEL SECURITY;
ALTER TABLE "game_private"."jinx_players"     ENABLE ROW LEVEL SECURITY;
ALTER TABLE "game_private"."jinx_submissions" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "game_private"."jinx_results"     ENABLE ROW LEVEL SECURITY;

-- BEGIN GENERATED SEED
-- Generated by scripts/build-seed.ts in the game repository. Do not edit by hand.
INSERT INTO game_private.jinx_scoring(tier, larry, avoider) VALUES
  ('easy', 9, 2),
  ('medium', 4, 2),
  ('hard', 3, 4),
  ('coin', 1, 4);
INSERT INTO game_private.jinx_rules(key, value) VALUES
  ('intro', 5),
  ('reveal', 7),
  ('round_end', 8),
  ('sweep', 3),
  ('pack', 1),
  ('mystery', 1),
  ('min_players', 3);
INSERT INTO game_private.jinx_questions(id, category, tier, prompt, answer_count) VALUES
  ('easy-farm-animal', 'animals', 'easy', 'Name a farm animal', 16),
  ('easy-common-pet', 'animals', 'easy', 'Name a common pet', 17),
  ('easy-zoo-animal', 'animals', 'easy', 'Name a zoo animal', 28),
  ('easy-sea-creature', 'ocean', 'easy', 'Name a sea creature', 23),
  ('easy-bird', 'animals', 'easy', 'Name a bird', 29),
  ('easy-bug', 'bugs', 'easy', 'Name a bug', 21),
  ('easy-reptile', 'animals', 'easy', 'Name a reptile', 17),
  ('easy-baby-animal', 'animals', 'easy', 'Name a baby animal', 16),
  ('easy-pizza-topping', 'food', 'easy', 'Name a pizza topping', 17),
  ('easy-fruit', 'food', 'easy', 'Name a fruit', 28),
  ('easy-vegetable', 'food', 'easy', 'Name a vegetable', 25),
  ('easy-breakfast-food', 'food', 'easy', 'Name a breakfast food', 19),
  ('easy-baked-treat', 'food', 'easy', 'Name a baked treat', 17),
  ('easy-type-pasta', 'food', 'easy', 'Name a type of pasta', 20),
  ('easy-flower', 'plants', 'easy', 'Name a flower', 26),
  ('easy-tree', 'plants', 'easy', 'Name a tree', 26),
  ('easy-sport', 'sports', 'easy', 'Name a sport', 29),
  ('easy-school-subject', 'school', 'easy', 'Name a school subject', 22),
  ('easy-school-supply', 'school', 'easy', 'Name a school supply', 24),
  ('easy-piece-furniture', 'home', 'easy', 'Name a piece of furniture', 18),
  ('easy-kitchen', 'home', 'easy', 'Name something in a kitchen', 26),
  ('easy-bathroom', 'home', 'easy', 'Name something in a bathroom', 23),
  ('easy-tool', 'tools', 'easy', 'Name a tool', 21),
  ('easy-musical-instrument', 'music', 'easy', 'Name a musical instrument', 29),
  ('easy-type-music', 'music', 'easy', 'Name a type of music', 21),
  ('easy-vehicle', 'transport', 'easy', 'Name a vehicle', 28),
  ('easy-part-car', 'transport', 'easy', 'Name a part of a car', 20),
  ('easy-type-weather', 'weather', 'easy', 'Name a type of weather', 21),
  ('easy-month-year', 'time', 'easy', 'Name a month of the year', 12),
  ('easy-body-part', 'body', 'easy', 'Name a body part you can see', 29),
  ('easy-item-clothing', 'clothing', 'easy', 'Name an item of clothing', 27),
  ('easy-common-job', 'jobs', 'easy', 'Name a common job', 28),
  ('easy-shape', 'shapes', 'easy', 'Name a shape', 22),
  ('easy-family-member', 'family', 'easy', 'Name a family member', 18),
  ('easy-feeling', 'feelings', 'easy', 'Name a feeling', 21),
  ('easy-type-building', 'buildings', 'easy', 'Name a type of building', 29),
  ('easy-body-water', 'geography', 'easy', 'Name a body of water', 18),
  ('easy-landform', 'geography', 'easy', 'Name a landform', 21),
  ('easy-sky', 'nature', 'easy', 'Name something you see in the sky', 18),
  ('easy-fairy-tale-creature', 'stories', 'easy', 'Name a fairy tale creature', 20),
  ('easy-dinosaur', 'prehistoric', 'easy', 'Name a dinosaur', 14),
  ('easy-greek-letter', 'language', 'easy', 'Name a Greek letter', 24),
  ('easy-birthday-party', 'party', 'easy', 'Name something at a birthday party', 17),
  ('easy-toy', 'toys', 'easy', 'Name a toy', 16),
  ('easy-crayon-color', 'colors', 'easy', 'Name a crayon color', 18),
  ('medium-day-week', 'time', 'medium', 'Name a day of the week', 7),
  ('medium-continent', 'geography', 'medium', 'Name a continent', 6),
  ('medium-primary-or-secondary-color', 'colors', 'medium', 'Name a primary or secondary color', 6),
  ('medium-color-rainbow', 'colors', 'medium', 'Name a color of the rainbow', 7),
  ('medium-time-day', 'time', 'medium', 'Name a time of day', 8),
  ('medium-3d-shape', 'shapes', 'medium', 'Name a 3D shape', 6),
  ('medium-unit-time', 'time', 'medium', 'Name a unit of time', 10),
  ('medium-chess-piece', 'games', 'medium', 'Name a chess piece', 6),
  ('medium-compass-direction', 'directions', 'medium', 'Name a compass direction', 8),
  ('medium-number-standard-die', 'games', 'medium', 'Name a number on a standard die', 6),
  ('medium-basic-emotion', 'feelings', 'medium', 'Name a basic emotion', 6),
  ('medium-part-plant', 'plants', 'medium', 'Name a part of a plant', 7),
  ('medium-part-tree', 'plants', 'medium', 'Name a part of a tree', 7),
  ('medium-type-shoe', 'clothing', 'medium', 'Name a type of shoe', 10),
  ('medium-way-cook-eggs', 'food', 'medium', 'Name a way to cook eggs', 6),
  ('medium-way-cook-food', 'food', 'medium', 'Name a way to cook food', 11),
  ('medium-kitchen-appliance', 'home', 'medium', 'Name a kitchen appliance', 11),
  ('medium-hot-drink', 'drinks', 'medium', 'Name a hot drink', 9),
  ('medium-citrus-fruit', 'food', 'medium', 'Name a citrus fruit', 9),
  ('medium-berry', 'food', 'medium', 'Name a berry', 11),
  ('medium-natural-disaster', 'nature', 'medium', 'Name a natural disaster', 11),
  ('medium-building-farm', 'buildings', 'medium', 'Name a building on a farm', 7),
  ('medium-part-book', 'school', 'medium', 'Name a part of a book', 8),
  ('medium-pet-bird', 'animals', 'medium', 'Name a pet bird', 6),
  ('medium-big-cat', 'animals', 'medium', 'Name a big cat', 8),
  ('medium-rodent', 'animals', 'medium', 'Name a rodent', 10),
  ('medium-primate', 'animals', 'medium', 'Name a primate', 9),
  ('medium-amphibian', 'animals', 'medium', 'Name an amphibian', 6),
  ('medium-marsupial', 'animals', 'medium', 'Name a marsupial', 9),
  ('medium-farm-crop', 'farm', 'medium', 'Name a farm crop', 11),
  ('medium-roman-numeral-letter', 'math', 'medium', 'Name a Roman numeral letter', 7),
  ('medium-musical-note-letter', 'music', 'medium', 'Name a musical note letter', 7),
  ('medium-part-speech', 'language', 'medium', 'Name a part of speech', 9),
  ('medium-winter-sport', 'sports', 'medium', 'Name a winter sport', 9),
  ('medium-water-sport', 'sports', 'medium', 'Name a water sport', 10),
  ('medium-martial-art', 'sports', 'medium', 'Name a martial art', 9),
  ('medium-four-sided-shape', 'shapes', 'medium', 'Name a four-sided shape', 7),
  ('medium-sandwich-meat', 'food', 'medium', 'Name a sandwich meat', 8),
  ('medium-santas-reindeer', 'holidays', 'medium', 'Name one of Santa''s reindeer', 9),
  ('medium-month-31-days', 'time', 'medium', 'Name a month with 31 days', 7),
  ('hard-season', 'time', 'hard', 'Name a season', 4),
  ('hard-card-suit', 'games', 'hard', 'Name a card suit', 4),
  ('hard-ocean', 'geography', 'hard', 'Name an ocean', 5),
  ('hard-color-traffic-light', 'transport', 'hard', 'Name a color on a traffic light', 3),
  ('hard-basic-taste', 'food', 'hard', 'Name a basic taste', 5),
  ('hard-five-senses', 'body', 'hard', 'Name one of the five senses', 5),
  ('hard-state-matter', 'science', 'hard', 'Name a state of matter', 4),
  ('hard-type-triangle-sides', 'math', 'hard', 'Name a type of triangle by its sides', 3),
  ('hard-cardinal-direction', 'directions', 'hard', 'Name a cardinal direction', 4),
  ('hard-basic-math-operation', 'math', 'hard', 'Name a basic math operation', 4),
  ('hard-layer-earth', 'earth', 'hard', 'Name a layer of the Earth', 3),
  ('hard-type-rock', 'earth', 'hard', 'Name a type of rock', 3),
  ('hard-us-coin', 'money', 'hard', 'Name a US coin', 5),
  ('hard-great-lake', 'geography', 'hard', 'Name a Great Lake', 5),
  ('hard-kind-precipitation', 'weather', 'hard', 'Name a kind of precipitation', 5),
  ('hard-type-angle', 'math', 'hard', 'Name a type of angle', 5),
  ('hard-part-egg', 'food', 'hard', 'Name a part of an egg', 3),
  ('hard-phase-moon', 'space', 'hard', 'Name a phase of the moon', 5),
  ('hard-meal-day', 'food', 'hard', 'Name a meal of the day', 4),
  ('hard-stage-butterflys-life', 'nature', 'hard', 'Name a stage in a butterfly''s life', 4),
  ('hard-color-us-flag', 'colors', 'hard', 'Name a color on the US flag', 3),
  ('hard-us-time-zone', 'geography', 'hard', 'Name a US time zone', 4),
  ('hard-swimming-stroke', 'sports', 'hard', 'Name a swimming stroke', 4),
  ('hard-volcanos-status', 'earth', 'hard', 'Name a volcano''s status', 3),
  ('hard-type-galaxy', 'space', 'hard', 'Name a type of galaxy', 3),
  ('hard-face-card', 'games', 'hard', 'Name a face card', 3),
  ('hard-layer-earths-atmosphere', 'earth', 'hard', 'Name a layer of Earth''s atmosphere', 5),
  ('hard-president-carved-mount-rushmore', 'history', 'hard', 'Name a president carved on Mount Rushmore', 4),
  ('hard-material-three-little-pigs-houses', 'stories', 'hard', 'Name a material in the Three Little Pigs'' houses', 3),
  ('hard-food-group', 'health', 'hard', 'Name a food group', 5),
  ('hard-classical-element', 'science', 'hard', 'Name a classical element', 4),
  ('hard-result-game', 'sports', 'hard', 'Name a result of a game', 3),
  ('hard-base-baseball', 'sports', 'hard', 'Name a base in baseball', 4),
  ('hard-olympic-medal', 'sports', 'hard', 'Name an Olympic medal', 3),
  ('hard-type-blood-vessel', 'body', 'hard', 'Name a type of blood vessel', 3),
  ('hard-month-30-days', 'time', 'hard', 'Name a month with 30 days', 4),
  ('hard-prime-number-below-ten', 'math', 'hard', 'Name a prime number below ten', 4),
  ('hard-letter-word-larry', 'language', 'hard', 'Name a letter in the word LARRY', 4),
  ('coin-heads-or-tails', 'games', 'coin', 'Heads or tails?', 2),
  ('coin-yes-or-no', 'general', 'coin', 'Yes or no?', 2),
  ('coin-sweet-or-salty', 'food', 'coin', 'Sweet or salty?', 2),
  ('coin-hot-or-cold', 'weather', 'coin', 'Hot or cold?', 2),
  ('coin-day-or-night', 'time', 'coin', 'Day or night?', 2),
  ('coin-left-or-right', 'directions', 'coin', 'Left or right?', 2),
  ('coin-up-or-down', 'directions', 'coin', 'Up or down?', 2),
  ('coin-cats-or-dogs', 'animals', 'coin', 'Cats or dogs?', 2),
  ('coin-summer-or-winter', 'weather', 'coin', 'Summer or winter?', 2),
  ('coin-big-or-small', 'general', 'coin', 'Big or small?', 2),
  ('coin-black-or-white', 'colors', 'coin', 'Black or white?', 2),
  ('coin-fast-or-slow', 'general', 'coin', 'Fast or slow?', 2),
  ('coin-stop-or-go', 'transport', 'coin', 'Stop or go?', 2),
  ('coin-true-or-false', 'school', 'coin', 'True or false?', 2),
  ('coin-odd-or-even', 'math', 'coin', 'Odd or even?', 2),
  ('coin-sun-or-moon', 'space', 'coin', 'Sun or moon?', 2),
  ('coin-land-or-sea', 'nature', 'coin', 'Land or sea?', 2),
  ('coin-fire-or-ice', 'nature', 'coin', 'Fire or ice?', 2),
  ('coin-beach-or-mountains', 'travel', 'coin', 'Beach or mountains?', 2),
  ('coin-sunrise-or-sunset', 'time', 'coin', 'Sunrise or sunset?', 2),
  ('coin-saturday-or-sunday', 'time', 'coin', 'Saturday or Sunday?', 2),
  ('coin-pen-or-pencil', 'school', 'coin', 'Pen or pencil?', 2),
  ('coin-tea-or-coffee', 'drinks', 'coin', 'Tea or coffee?', 2),
  ('coin-pizza-or-burgers', 'food', 'coin', 'Pizza or burgers?', 2),
  ('coin-spring-or-autumn', 'weather', 'coin', 'Spring or autumn?', 2),
  ('coin-cake-or-pie', 'sweets', 'coin', 'Cake or pie?', 2),
  ('coin-chocolate-or-vanilla', 'sweets', 'coin', 'Chocolate or vanilla?', 2),
  ('coin-book-or-movie', 'entertainment', 'coin', 'Book or movie?', 2),
  ('coin-past-or-future', 'time', 'coin', 'Past or future?', 2),
  ('coin-chess-or-checkers', 'games', 'coin', 'Chess or checkers?', 2),
  ('coin-lion-or-tiger', 'animals', 'coin', 'Lion or tiger?', 2),
  ('coin-apple-or-banana', 'food', 'coin', 'Apple or banana?', 2),
  ('coin-bus-or-train', 'transport', 'coin', 'Bus or train?', 2),
  ('coin-plane-or-boat', 'transport', 'coin', 'Plane or boat?', 2),
  ('coin-piano-or-guitar', 'music', 'coin', 'Piano or guitar?', 2),
  ('coin-solar-or-lunar-eclipse', 'space', 'coin', 'Solar or lunar eclipse?', 2),
  ('coin-clockwise-or-counterclockwise', 'time', 'coin', 'Clockwise or counterclockwise?', 2),
  ('coin-canada-or-mexico', 'geography', 'coin', 'Canada or Mexico?', 2),
  ('coin-numerator-or-denominator', 'math', 'coin', 'Numerator or denominator?', 2),
  ('coin-high-or-low-tide', 'nature', 'coin', 'High or low tide?', 2);
INSERT INTO game_private.jinx_answers(question_id, canonical, alias) VALUES
  ('easy-farm-animal', 'cow', 'cow'),
  ('easy-farm-animal', 'cow', 'cows'),
  ('easy-farm-animal', 'cow', 'cattle'),
  ('easy-farm-animal', 'cow', 'bull'),
  ('easy-farm-animal', 'cow', 'bulls'),
  ('easy-farm-animal', 'cow', 'calf'),
  ('easy-farm-animal', 'cow', 'calves'),
  ('easy-farm-animal', 'pig', 'pig'),
  ('easy-farm-animal', 'pig', 'pigs'),
  ('easy-farm-animal', 'pig', 'hog'),
  ('easy-farm-animal', 'pig', 'hogs'),
  ('easy-farm-animal', 'horse', 'horse'),
  ('easy-farm-animal', 'horse', 'horses'),
  ('easy-farm-animal', 'sheep', 'sheep'),
  ('easy-farm-animal', 'sheep', 'lamb'),
  ('easy-farm-animal', 'sheep', 'lambs'),
  ('easy-farm-animal', 'goat', 'goat'),
  ('easy-farm-animal', 'goat', 'goats'),
  ('easy-farm-animal', 'chicken', 'chicken'),
  ('easy-farm-animal', 'chicken', 'chickens'),
  ('easy-farm-animal', 'chicken', 'hen'),
  ('easy-farm-animal', 'chicken', 'hens'),
  ('easy-farm-animal', 'duck', 'duck'),
  ('easy-farm-animal', 'duck', 'ducks'),
  ('easy-farm-animal', 'goose', 'goose'),
  ('easy-farm-animal', 'goose', 'geese'),
  ('easy-farm-animal', 'turkey', 'turkey'),
  ('easy-farm-animal', 'turkey', 'turkeys'),
  ('easy-farm-animal', 'donkey', 'donkey'),
  ('easy-farm-animal', 'donkey', 'donkeys'),
  ('easy-farm-animal', 'rooster', 'rooster'),
  ('easy-farm-animal', 'rooster', 'roosters'),
  ('easy-farm-animal', 'llama', 'llama'),
  ('easy-farm-animal', 'llama', 'llamas'),
  ('easy-farm-animal', 'alpaca', 'alpaca'),
  ('easy-farm-animal', 'alpaca', 'alpacas'),
  ('easy-farm-animal', 'rabbit', 'rabbit'),
  ('easy-farm-animal', 'rabbit', 'rabbits'),
  ('easy-farm-animal', 'mule', 'mule'),
  ('easy-farm-animal', 'mule', 'mules'),
  ('easy-farm-animal', 'ox', 'ox'),
  ('easy-farm-animal', 'ox', 'oxen'),
  ('easy-common-pet', 'dog', 'dog'),
  ('easy-common-pet', 'dog', 'dogs'),
  ('easy-common-pet', 'dog', 'puppy'),
  ('easy-common-pet', 'dog', 'puppies'),
  ('easy-common-pet', 'cat', 'cat'),
  ('easy-common-pet', 'cat', 'cats'),
  ('easy-common-pet', 'cat', 'kitten'),
  ('easy-common-pet', 'cat', 'kittens'),
  ('easy-common-pet', 'fish', 'fish'),
  ('easy-common-pet', 'bird', 'bird'),
  ('easy-common-pet', 'bird', 'birds'),
  ('easy-common-pet', 'hamster', 'hamster'),
  ('easy-common-pet', 'hamster', 'hamsters'),
  ('easy-common-pet', 'rabbit', 'rabbit'),
  ('easy-common-pet', 'rabbit', 'rabbits'),
  ('easy-common-pet', 'rabbit', 'bunny'),
  ('easy-common-pet', 'rabbit', 'bunnies'),
  ('easy-common-pet', 'turtle', 'turtle'),
  ('easy-common-pet', 'turtle', 'turtles'),
  ('easy-common-pet', 'snake', 'snake'),
  ('easy-common-pet', 'snake', 'snakes'),
  ('easy-common-pet', 'lizard', 'lizard'),
  ('easy-common-pet', 'lizard', 'lizards'),
  ('easy-common-pet', 'horse', 'horse'),
  ('easy-common-pet', 'horse', 'horses'),
  ('easy-common-pet', 'parrot', 'parrot'),
  ('easy-common-pet', 'parrot', 'parrots'),
  ('easy-common-pet', 'goldfish', 'goldfish'),
  ('easy-common-pet', 'ferret', 'ferret'),
  ('easy-common-pet', 'ferret', 'ferrets'),
  ('easy-common-pet', 'mouse', 'mouse'),
  ('easy-common-pet', 'mouse', 'mice'),
  ('easy-common-pet', 'gerbil', 'gerbil'),
  ('easy-common-pet', 'gerbil', 'gerbils'),
  ('easy-common-pet', 'guineapig', 'guineapig'),
  ('easy-common-pet', 'guineapig', 'guineapigs'),
  ('easy-common-pet', 'rat', 'rat'),
  ('easy-common-pet', 'rat', 'rats'),
  ('easy-zoo-animal', 'lion', 'lion'),
  ('easy-zoo-animal', 'lion', 'lions'),
  ('easy-zoo-animal', 'tiger', 'tiger'),
  ('easy-zoo-animal', 'tiger', 'tigers'),
  ('easy-zoo-animal', 'bear', 'bear'),
  ('easy-zoo-animal', 'bear', 'bears'),
  ('easy-zoo-animal', 'elephant', 'elephant'),
  ('easy-zoo-animal', 'elephant', 'elephants'),
  ('easy-zoo-animal', 'giraffe', 'giraffe'),
  ('easy-zoo-animal', 'giraffe', 'giraffes'),
  ('easy-zoo-animal', 'zebra', 'zebra'),
  ('easy-zoo-animal', 'zebra', 'zebras'),
  ('easy-zoo-animal', 'monkey', 'monkey'),
  ('easy-zoo-animal', 'monkey', 'monkeys'),
  ('easy-zoo-animal', 'gorilla', 'gorilla'),
  ('easy-zoo-animal', 'gorilla', 'gorillas'),
  ('easy-zoo-animal', 'penguin', 'penguin'),
  ('easy-zoo-animal', 'penguin', 'penguins'),
  ('easy-zoo-animal', 'hippo', 'hippo'),
  ('easy-zoo-animal', 'hippo', 'hippos'),
  ('easy-zoo-animal', 'hippo', 'hippopotamus'),
  ('easy-zoo-animal', 'hippo', 'hippopotamuses'),
  ('easy-zoo-animal', 'rhino', 'rhino'),
  ('easy-zoo-animal', 'rhino', 'rhinos'),
  ('easy-zoo-animal', 'rhino', 'rhinoceros'),
  ('easy-zoo-animal', 'rhino', 'rhinoceroses'),
  ('easy-zoo-animal', 'kangaroo', 'kangaroo'),
  ('easy-zoo-animal', 'kangaroo', 'kangaroos'),
  ('easy-zoo-animal', 'panda', 'panda'),
  ('easy-zoo-animal', 'panda', 'pandas'),
  ('easy-zoo-animal', 'cheetah', 'cheetah'),
  ('easy-zoo-animal', 'cheetah', 'cheetahs'),
  ('easy-zoo-animal', 'leopard', 'leopard'),
  ('easy-zoo-animal', 'leopard', 'leopards'),
  ('easy-zoo-animal', 'flamingo', 'flamingo'),
  ('easy-zoo-animal', 'flamingo', 'flamingos'),
  ('easy-zoo-animal', 'crocodile', 'crocodile'),
  ('easy-zoo-animal', 'crocodile', 'crocodiles'),
  ('easy-zoo-animal', 'camel', 'camel'),
  ('easy-zoo-animal', 'camel', 'camels'),
  ('easy-zoo-animal', 'otter', 'otter'),
  ('easy-zoo-animal', 'otter', 'otters'),
  ('easy-zoo-animal', 'seal', 'seal'),
  ('easy-zoo-animal', 'seal', 'seals'),
  ('easy-zoo-animal', 'koala', 'koala'),
  ('easy-zoo-animal', 'koala', 'koalas'),
  ('easy-zoo-animal', 'ostrich', 'ostrich'),
  ('easy-zoo-animal', 'ostrich', 'ostriches'),
  ('easy-zoo-animal', 'wolf', 'wolf'),
  ('easy-zoo-animal', 'wolf', 'wolves'),
  ('easy-zoo-animal', 'snake', 'snake'),
  ('easy-zoo-animal', 'snake', 'snakes'),
  ('easy-zoo-animal', 'alligator', 'alligator'),
  ('easy-zoo-animal', 'alligator', 'alligators'),
  ('easy-zoo-animal', 'chimpanzee', 'chimpanzee'),
  ('easy-zoo-animal', 'chimpanzee', 'chimpanzees'),
  ('easy-zoo-animal', 'chimpanzee', 'chimp'),
  ('easy-zoo-animal', 'chimpanzee', 'chimps'),
  ('easy-zoo-animal', 'orangutan', 'orangutan'),
  ('easy-zoo-animal', 'orangutan', 'orangutans'),
  ('easy-zoo-animal', 'peacock', 'peacock'),
  ('easy-zoo-animal', 'peacock', 'peacocks'),
  ('easy-sea-creature', 'fish', 'fish'),
  ('easy-sea-creature', 'shark', 'shark'),
  ('easy-sea-creature', 'shark', 'sharks'),
  ('easy-sea-creature', 'whale', 'whale'),
  ('easy-sea-creature', 'whale', 'whales'),
  ('easy-sea-creature', 'dolphin', 'dolphin'),
  ('easy-sea-creature', 'dolphin', 'dolphins'),
  ('easy-sea-creature', 'octopus', 'octopus'),
  ('easy-sea-creature', 'octopus', 'octopuses'),
  ('easy-sea-creature', 'octopus', 'octopi'),
  ('easy-sea-creature', 'crab', 'crab'),
  ('easy-sea-creature', 'crab', 'crabs'),
  ('easy-sea-creature', 'lobster', 'lobster'),
  ('easy-sea-creature', 'lobster', 'lobsters'),
  ('easy-sea-creature', 'jellyfish', 'jellyfish'),
  ('easy-sea-creature', 'starfish', 'starfish'),
  ('easy-sea-creature', 'seahorse', 'seahorse'),
  ('easy-sea-creature', 'seahorse', 'seahorses'),
  ('easy-sea-creature', 'turtle', 'turtle'),
  ('easy-sea-creature', 'turtle', 'turtles'),
  ('easy-sea-creature', 'seal', 'seal'),
  ('easy-sea-creature', 'seal', 'seals'),
  ('easy-sea-creature', 'squid', 'squid'),
  ('easy-sea-creature', 'shrimp', 'shrimp'),
  ('easy-sea-creature', 'eel', 'eel'),
  ('easy-sea-creature', 'eel', 'eels'),
  ('easy-sea-creature', 'stingray', 'stingray'),
  ('easy-sea-creature', 'stingray', 'stingrays'),
  ('easy-sea-creature', 'clam', 'clam'),
  ('easy-sea-creature', 'clam', 'clams'),
  ('easy-sea-creature', 'oyster', 'oyster'),
  ('easy-sea-creature', 'oyster', 'oysters'),
  ('easy-sea-creature', 'walrus', 'walrus'),
  ('easy-sea-creature', 'walrus', 'walruses'),
  ('easy-sea-creature', 'manatee', 'manatee'),
  ('easy-sea-creature', 'manatee', 'manatees'),
  ('easy-sea-creature', 'orca', 'orca'),
  ('easy-sea-creature', 'orca', 'orcas'),
  ('easy-sea-creature', 'orca', 'killerwhale'),
  ('easy-sea-creature', 'otter', 'otter'),
  ('easy-sea-creature', 'otter', 'otters'),
  ('easy-sea-creature', 'penguin', 'penguin'),
  ('easy-sea-creature', 'penguin', 'penguins'),
  ('easy-bird', 'robin', 'robin'),
  ('easy-bird', 'robin', 'robins'),
  ('easy-bird', 'eagle', 'eagle'),
  ('easy-bird', 'eagle', 'eagles'),
  ('easy-bird', 'owl', 'owl'),
  ('easy-bird', 'owl', 'owls'),
  ('easy-bird', 'crow', 'crow'),
  ('easy-bird', 'crow', 'crows'),
  ('easy-bird', 'sparrow', 'sparrow'),
  ('easy-bird', 'sparrow', 'sparrows'),
  ('easy-bird', 'duck', 'duck'),
  ('easy-bird', 'duck', 'ducks'),
  ('easy-bird', 'penguin', 'penguin'),
  ('easy-bird', 'penguin', 'penguins'),
  ('easy-bird', 'parrot', 'parrot'),
  ('easy-bird', 'parrot', 'parrots'),
  ('easy-bird', 'hawk', 'hawk'),
  ('easy-bird', 'hawk', 'hawks'),
  ('easy-bird', 'pigeon', 'pigeon'),
  ('easy-bird', 'pigeon', 'pigeons'),
  ('easy-bird', 'seagull', 'seagull'),
  ('easy-bird', 'seagull', 'seagulls'),
  ('easy-bird', 'seagull', 'gull'),
  ('easy-bird', 'seagull', 'gulls'),
  ('easy-bird', 'swan', 'swan'),
  ('easy-bird', 'swan', 'swans'),
  ('easy-bird', 'goose', 'goose'),
  ('easy-bird', 'goose', 'geese'),
  ('easy-bird', 'chicken', 'chicken'),
  ('easy-bird', 'chicken', 'chickens'),
  ('easy-bird', 'ostrich', 'ostrich'),
  ('easy-bird', 'ostrich', 'ostriches'),
  ('easy-bird', 'flamingo', 'flamingo'),
  ('easy-bird', 'flamingo', 'flamingos'),
  ('easy-bird', 'peacock', 'peacock'),
  ('easy-bird', 'peacock', 'peacocks'),
  ('easy-bird', 'cardinal', 'cardinal'),
  ('easy-bird', 'cardinal', 'cardinals'),
  ('easy-bird', 'bluejay', 'bluejay'),
  ('easy-bird', 'bluejay', 'bluejays'),
  ('easy-bird', 'woodpecker', 'woodpecker'),
  ('easy-bird', 'woodpecker', 'woodpeckers'),
  ('easy-bird', 'hummingbird', 'hummingbird'),
  ('easy-bird', 'hummingbird', 'hummingbirds'),
  ('easy-bird', 'falcon', 'falcon'),
  ('easy-bird', 'falcon', 'falcons'),
  ('easy-bird', 'vulture', 'vulture'),
  ('easy-bird', 'vulture', 'vultures'),
  ('easy-bird', 'turkey', 'turkey'),
  ('easy-bird', 'turkey', 'turkeys'),
  ('easy-bird', 'canary', 'canary'),
  ('easy-bird', 'canary', 'canaries'),
  ('easy-bird', 'cuckoo', 'cuckoo'),
  ('easy-bird', 'cuckoo', 'cuckoos'),
  ('easy-bird', 'raven', 'raven'),
  ('easy-bird', 'raven', 'ravens'),
  ('easy-bird', 'finch', 'finch'),
  ('easy-bird', 'finch', 'finches'),
  ('easy-bird', 'pelican', 'pelican'),
  ('easy-bird', 'pelican', 'pelicans'),
  ('easy-bug', 'ant', 'ant'),
  ('easy-bug', 'ant', 'ants'),
  ('easy-bug', 'bee', 'bee'),
  ('easy-bug', 'bee', 'bees'),
  ('easy-bug', 'bee', 'bumblebee'),
  ('easy-bug', 'bee', 'bumblebees'),
  ('easy-bug', 'fly', 'fly'),
  ('easy-bug', 'fly', 'flies'),
  ('easy-bug', 'butterfly', 'butterfly'),
  ('easy-bug', 'butterfly', 'butterflies'),
  ('easy-bug', 'spider', 'spider'),
  ('easy-bug', 'spider', 'spiders'),
  ('easy-bug', 'mosquito', 'mosquito'),
  ('easy-bug', 'mosquito', 'mosquitos'),
  ('easy-bug', 'mosquito', 'mosquitoes'),
  ('easy-bug', 'ladybug', 'ladybug'),
  ('easy-bug', 'ladybug', 'ladybugs'),
  ('easy-bug', 'ladybug', 'ladybird'),
  ('easy-bug', 'ladybug', 'ladybirds'),
  ('easy-bug', 'beetle', 'beetle'),
  ('easy-bug', 'beetle', 'beetles'),
  ('easy-bug', 'grasshopper', 'grasshopper'),
  ('easy-bug', 'grasshopper', 'grasshoppers'),
  ('easy-bug', 'cricket', 'cricket'),
  ('easy-bug', 'cricket', 'crickets'),
  ('easy-bug', 'wasp', 'wasp'),
  ('easy-bug', 'wasp', 'wasps'),
  ('easy-bug', 'wasp', 'hornet'),
  ('easy-bug', 'wasp', 'hornets'),
  ('easy-bug', 'moth', 'moth'),
  ('easy-bug', 'moth', 'moths'),
  ('easy-bug', 'dragonfly', 'dragonfly'),
  ('easy-bug', 'dragonfly', 'dragonflies'),
  ('easy-bug', 'caterpillar', 'caterpillar'),
  ('easy-bug', 'caterpillar', 'caterpillars'),
  ('easy-bug', 'cockroach', 'cockroach'),
  ('easy-bug', 'cockroach', 'cockroaches'),
  ('easy-bug', 'cockroach', 'roach'),
  ('easy-bug', 'cockroach', 'roaches'),
  ('easy-bug', 'firefly', 'firefly'),
  ('easy-bug', 'firefly', 'fireflies'),
  ('easy-bug', 'firefly', 'lightningbug'),
  ('easy-bug', 'firefly', 'lightningbugs'),
  ('easy-bug', 'flea', 'flea'),
  ('easy-bug', 'flea', 'fleas'),
  ('easy-bug', 'tick', 'tick'),
  ('easy-bug', 'tick', 'ticks'),
  ('easy-bug', 'centipede', 'centipede'),
  ('easy-bug', 'centipede', 'centipedes'),
  ('easy-bug', 'worm', 'worm'),
  ('easy-bug', 'worm', 'worms'),
  ('easy-bug', 'termite', 'termite'),
  ('easy-bug', 'termite', 'termites'),
  ('easy-reptile', 'snake', 'snake'),
  ('easy-reptile', 'snake', 'snakes'),
  ('easy-reptile', 'lizard', 'lizard'),
  ('easy-reptile', 'lizard', 'lizards'),
  ('easy-reptile', 'turtle', 'turtle'),
  ('easy-reptile', 'turtle', 'turtles'),
  ('easy-reptile', 'tortoise', 'tortoise'),
  ('easy-reptile', 'tortoise', 'tortoises'),
  ('easy-reptile', 'crocodile', 'crocodile'),
  ('easy-reptile', 'crocodile', 'crocodiles'),
  ('easy-reptile', 'alligator', 'alligator'),
  ('easy-reptile', 'alligator', 'alligators'),
  ('easy-reptile', 'alligator', 'gator'),
  ('easy-reptile', 'alligator', 'gators'),
  ('easy-reptile', 'gecko', 'gecko'),
  ('easy-reptile', 'gecko', 'geckos'),
  ('easy-reptile', 'iguana', 'iguana'),
  ('easy-reptile', 'iguana', 'iguanas'),
  ('easy-reptile', 'chameleon', 'chameleon'),
  ('easy-reptile', 'chameleon', 'chameleons'),
  ('easy-reptile', 'cobra', 'cobra'),
  ('easy-reptile', 'cobra', 'cobras'),
  ('easy-reptile', 'python', 'python'),
  ('easy-reptile', 'python', 'pythons'),
  ('easy-reptile', 'komodo', 'komodo'),
  ('easy-reptile', 'komodo', 'komododragon'),
  ('easy-reptile', 'viper', 'viper'),
  ('easy-reptile', 'viper', 'vipers'),
  ('easy-reptile', 'rattlesnake', 'rattlesnake'),
  ('easy-reptile', 'rattlesnake', 'rattlesnakes'),
  ('easy-reptile', 'boa', 'boa'),
  ('easy-reptile', 'boa', 'boas'),
  ('easy-reptile', 'skink', 'skink'),
  ('easy-reptile', 'skink', 'skinks'),
  ('easy-reptile', 'anaconda', 'anaconda'),
  ('easy-reptile', 'anaconda', 'anacondas'),
  ('easy-baby-animal', 'puppy', 'puppy'),
  ('easy-baby-animal', 'puppy', 'puppies'),
  ('easy-baby-animal', 'puppy', 'pup'),
  ('easy-baby-animal', 'puppy', 'pups'),
  ('easy-baby-animal', 'kitten', 'kitten'),
  ('easy-baby-animal', 'kitten', 'kittens'),
  ('easy-baby-animal', 'calf', 'calf'),
  ('easy-baby-animal', 'calf', 'calves'),
  ('easy-baby-animal', 'lamb', 'lamb'),
  ('easy-baby-animal', 'lamb', 'lambs'),
  ('easy-baby-animal', 'chick', 'chick'),
  ('easy-baby-animal', 'chick', 'chicks'),
  ('easy-baby-animal', 'cub', 'cub'),
  ('easy-baby-animal', 'cub', 'cubs'),
  ('easy-baby-animal', 'foal', 'foal'),
  ('easy-baby-animal', 'foal', 'foals'),
  ('easy-baby-animal', 'foal', 'colt'),
  ('easy-baby-animal', 'foal', 'colts'),
  ('easy-baby-animal', 'piglet', 'piglet'),
  ('easy-baby-animal', 'piglet', 'piglets'),
  ('easy-baby-animal', 'duckling', 'duckling'),
  ('easy-baby-animal', 'duckling', 'ducklings'),
  ('easy-baby-animal', 'fawn', 'fawn'),
  ('easy-baby-animal', 'fawn', 'fawns'),
  ('easy-baby-animal', 'joey', 'joey'),
  ('easy-baby-animal', 'joey', 'joeys'),
  ('easy-baby-animal', 'tadpole', 'tadpole'),
  ('easy-baby-animal', 'tadpole', 'tadpoles'),
  ('easy-baby-animal', 'kid', 'kid'),
  ('easy-baby-animal', 'kid', 'kids'),
  ('easy-baby-animal', 'bunny', 'bunny'),
  ('easy-baby-animal', 'bunny', 'bunnies'),
  ('easy-baby-animal', 'gosling', 'gosling'),
  ('easy-baby-animal', 'gosling', 'goslings'),
  ('easy-baby-animal', 'cygnet', 'cygnet'),
  ('easy-baby-animal', 'cygnet', 'cygnets'),
  ('easy-pizza-topping', 'pepperoni', 'pepperoni'),
  ('easy-pizza-topping', 'pepperoni', 'pepperonis'),
  ('easy-pizza-topping', 'cheese', 'cheese'),
  ('easy-pizza-topping', 'mushroom', 'mushroom'),
  ('easy-pizza-topping', 'mushroom', 'mushrooms'),
  ('easy-pizza-topping', 'sausage', 'sausage'),
  ('easy-pizza-topping', 'sausage', 'sausages'),
  ('easy-pizza-topping', 'onion', 'onion'),
  ('easy-pizza-topping', 'onion', 'onions'),
  ('easy-pizza-topping', 'olive', 'olive'),
  ('easy-pizza-topping', 'olive', 'olives'),
  ('easy-pizza-topping', 'pepper', 'pepper'),
  ('easy-pizza-topping', 'pepper', 'peppers'),
  ('easy-pizza-topping', 'pineapple', 'pineapple'),
  ('easy-pizza-topping', 'pineapple', 'pineapples'),
  ('easy-pizza-topping', 'bacon', 'bacon'),
  ('easy-pizza-topping', 'ham', 'ham'),
  ('easy-pizza-topping', 'spinach', 'spinach'),
  ('easy-pizza-topping', 'tomato', 'tomato'),
  ('easy-pizza-topping', 'tomato', 'tomatoes'),
  ('easy-pizza-topping', 'chicken', 'chicken'),
  ('easy-pizza-topping', 'anchovy', 'anchovy'),
  ('easy-pizza-topping', 'anchovy', 'anchovies'),
  ('easy-pizza-topping', 'basil', 'basil'),
  ('easy-pizza-topping', 'garlic', 'garlic'),
  ('easy-pizza-topping', 'beef', 'beef'),
  ('easy-fruit', 'apple', 'apple'),
  ('easy-fruit', 'apple', 'apples'),
  ('easy-fruit', 'banana', 'banana'),
  ('easy-fruit', 'banana', 'bananas'),
  ('easy-fruit', 'orange', 'orange'),
  ('easy-fruit', 'orange', 'oranges'),
  ('easy-fruit', 'grape', 'grape'),
  ('easy-fruit', 'grape', 'grapes'),
  ('easy-fruit', 'strawberry', 'strawberry'),
  ('easy-fruit', 'strawberry', 'strawberries'),
  ('easy-fruit', 'pear', 'pear'),
  ('easy-fruit', 'pear', 'pears'),
  ('easy-fruit', 'peach', 'peach'),
  ('easy-fruit', 'peach', 'peaches'),
  ('easy-fruit', 'cherry', 'cherry'),
  ('easy-fruit', 'cherry', 'cherries'),
  ('easy-fruit', 'watermelon', 'watermelon'),
  ('easy-fruit', 'watermelon', 'watermelons'),
  ('easy-fruit', 'pineapple', 'pineapple'),
  ('easy-fruit', 'pineapple', 'pineapples'),
  ('easy-fruit', 'lemon', 'lemon'),
  ('easy-fruit', 'lemon', 'lemons'),
  ('easy-fruit', 'mango', 'mango'),
  ('easy-fruit', 'mango', 'mangos'),
  ('easy-fruit', 'mango', 'mangoes'),
  ('easy-fruit', 'blueberry', 'blueberry'),
  ('easy-fruit', 'blueberry', 'blueberries'),
  ('easy-fruit', 'raspberry', 'raspberry'),
  ('easy-fruit', 'raspberry', 'raspberries'),
  ('easy-fruit', 'plum', 'plum'),
  ('easy-fruit', 'plum', 'plums'),
  ('easy-fruit', 'kiwi', 'kiwi'),
  ('easy-fruit', 'kiwi', 'kiwis'),
  ('easy-fruit', 'melon', 'melon'),
  ('easy-fruit', 'melon', 'melons'),
  ('easy-fruit', 'lime', 'lime'),
  ('easy-fruit', 'lime', 'limes'),
  ('easy-fruit', 'apricot', 'apricot'),
  ('easy-fruit', 'apricot', 'apricots'),
  ('easy-fruit', 'coconut', 'coconut'),
  ('easy-fruit', 'coconut', 'coconuts'),
  ('easy-fruit', 'grapefruit', 'grapefruit'),
  ('easy-fruit', 'grapefruit', 'grapefruits'),
  ('easy-fruit', 'blackberry', 'blackberry'),
  ('easy-fruit', 'blackberry', 'blackberries'),
  ('easy-fruit', 'cantaloupe', 'cantaloupe'),
  ('easy-fruit', 'cantaloupe', 'cantaloupes'),
  ('easy-fruit', 'papaya', 'papaya'),
  ('easy-fruit', 'papaya', 'papayas'),
  ('easy-fruit', 'nectarine', 'nectarine'),
  ('easy-fruit', 'nectarine', 'nectarines'),
  ('easy-fruit', 'pomegranate', 'pomegranate'),
  ('easy-fruit', 'pomegranate', 'pomegranates'),
  ('easy-fruit', 'fig', 'fig'),
  ('easy-fruit', 'fig', 'figs'),
  ('easy-fruit', 'cranberry', 'cranberry'),
  ('easy-fruit', 'cranberry', 'cranberries'),
  ('easy-vegetable', 'carrot', 'carrot'),
  ('easy-vegetable', 'carrot', 'carrots'),
  ('easy-vegetable', 'potato', 'potato'),
  ('easy-vegetable', 'potato', 'potatoes'),
  ('easy-vegetable', 'onion', 'onion'),
  ('easy-vegetable', 'onion', 'onions'),
  ('easy-vegetable', 'broccoli', 'broccoli'),
  ('easy-vegetable', 'corn', 'corn'),
  ('easy-vegetable', 'lettuce', 'lettuce'),
  ('easy-vegetable', 'cucumber', 'cucumber'),
  ('easy-vegetable', 'cucumber', 'cucumbers'),
  ('easy-vegetable', 'peas', 'peas'),
  ('easy-vegetable', 'peas', 'pea'),
  ('easy-vegetable', 'spinach', 'spinach'),
  ('easy-vegetable', 'celery', 'celery'),
  ('easy-vegetable', 'cabbage', 'cabbage'),
  ('easy-vegetable', 'cabbage', 'cabbages'),
  ('easy-vegetable', 'cauliflower', 'cauliflower'),
  ('easy-vegetable', 'beans', 'beans'),
  ('easy-vegetable', 'beans', 'bean'),
  ('easy-vegetable', 'radish', 'radish'),
  ('easy-vegetable', 'radish', 'radishes'),
  ('easy-vegetable', 'asparagus', 'asparagus'),
  ('easy-vegetable', 'beet', 'beet'),
  ('easy-vegetable', 'beet', 'beets'),
  ('easy-vegetable', 'turnip', 'turnip'),
  ('easy-vegetable', 'turnip', 'turnips'),
  ('easy-vegetable', 'zucchini', 'zucchini'),
  ('easy-vegetable', 'zucchini', 'zucchinis'),
  ('easy-vegetable', 'kale', 'kale'),
  ('easy-vegetable', 'garlic', 'garlic'),
  ('easy-vegetable', 'leek', 'leek'),
  ('easy-vegetable', 'leek', 'leeks'),
  ('easy-vegetable', 'pepper', 'pepper'),
  ('easy-vegetable', 'pepper', 'peppers'),
  ('easy-vegetable', 'squash', 'squash'),
  ('easy-vegetable', 'squash', 'squashes'),
  ('easy-vegetable', 'pumpkin', 'pumpkin'),
  ('easy-vegetable', 'pumpkin', 'pumpkins'),
  ('easy-vegetable', 'eggplant', 'eggplant'),
  ('easy-vegetable', 'eggplant', 'eggplants'),
  ('easy-breakfast-food', 'eggs', 'eggs'),
  ('easy-breakfast-food', 'eggs', 'egg'),
  ('easy-breakfast-food', 'bacon', 'bacon'),
  ('easy-breakfast-food', 'toast', 'toast'),
  ('easy-breakfast-food', 'cereal', 'cereal'),
  ('easy-breakfast-food', 'cereal', 'cereals'),
  ('easy-breakfast-food', 'pancakes', 'pancakes'),
  ('easy-breakfast-food', 'pancakes', 'pancake'),
  ('easy-breakfast-food', 'waffles', 'waffles'),
  ('easy-breakfast-food', 'waffles', 'waffle'),
  ('easy-breakfast-food', 'oatmeal', 'oatmeal'),
  ('easy-breakfast-food', 'oatmeal', 'oats'),
  ('easy-breakfast-food', 'oatmeal', 'porridge'),
  ('easy-breakfast-food', 'sausage', 'sausage'),
  ('easy-breakfast-food', 'sausage', 'sausages'),
  ('easy-breakfast-food', 'bagel', 'bagel'),
  ('easy-breakfast-food', 'bagel', 'bagels'),
  ('easy-breakfast-food', 'muffin', 'muffin'),
  ('easy-breakfast-food', 'muffin', 'muffins'),
  ('easy-breakfast-food', 'yogurt', 'yogurt'),
  ('easy-breakfast-food', 'yogurt', 'yoghurt'),
  ('easy-breakfast-food', 'donut', 'donut'),
  ('easy-breakfast-food', 'donut', 'donuts'),
  ('easy-breakfast-food', 'donut', 'doughnut'),
  ('easy-breakfast-food', 'donut', 'doughnuts'),
  ('easy-breakfast-food', 'biscuit', 'biscuit'),
  ('easy-breakfast-food', 'biscuit', 'biscuits'),
  ('easy-breakfast-food', 'croissant', 'croissant'),
  ('easy-breakfast-food', 'croissant', 'croissants'),
  ('easy-breakfast-food', 'omelet', 'omelet'),
  ('easy-breakfast-food', 'omelet', 'omelets'),
  ('easy-breakfast-food', 'omelet', 'omelette'),
  ('easy-breakfast-food', 'omelet', 'omelettes'),
  ('easy-breakfast-food', 'hashbrowns', 'hashbrowns'),
  ('easy-breakfast-food', 'hashbrowns', 'hashbrown'),
  ('easy-breakfast-food', 'granola', 'granola'),
  ('easy-breakfast-food', 'fruit', 'fruit'),
  ('easy-breakfast-food', 'grits', 'grits'),
  ('easy-baked-treat', 'cake', 'cake'),
  ('easy-baked-treat', 'cake', 'cakes'),
  ('easy-baked-treat', 'pie', 'pie'),
  ('easy-baked-treat', 'pie', 'pies'),
  ('easy-baked-treat', 'cookie', 'cookie'),
  ('easy-baked-treat', 'cookie', 'cookies'),
  ('easy-baked-treat', 'brownie', 'brownie'),
  ('easy-baked-treat', 'brownie', 'brownies'),
  ('easy-baked-treat', 'cupcake', 'cupcake'),
  ('easy-baked-treat', 'cupcake', 'cupcakes'),
  ('easy-baked-treat', 'muffin', 'muffin'),
  ('easy-baked-treat', 'muffin', 'muffins'),
  ('easy-baked-treat', 'tart', 'tart'),
  ('easy-baked-treat', 'tart', 'tarts'),
  ('easy-baked-treat', 'cobbler', 'cobbler'),
  ('easy-baked-treat', 'cobbler', 'cobblers'),
  ('easy-baked-treat', 'pastry', 'pastry'),
  ('easy-baked-treat', 'pastry', 'pastries'),
  ('easy-baked-treat', 'scone', 'scone'),
  ('easy-baked-treat', 'scone', 'scones'),
  ('easy-baked-treat', 'eclair', 'eclair'),
  ('easy-baked-treat', 'eclair', 'eclairs'),
  ('easy-baked-treat', 'macaron', 'macaron'),
  ('easy-baked-treat', 'macaron', 'macarons'),
  ('easy-baked-treat', 'biscuit', 'biscuit'),
  ('easy-baked-treat', 'biscuit', 'biscuits'),
  ('easy-baked-treat', 'danish', 'danish'),
  ('easy-baked-treat', 'danish', 'danishes'),
  ('easy-baked-treat', 'strudel', 'strudel'),
  ('easy-baked-treat', 'strudel', 'strudels'),
  ('easy-baked-treat', 'shortbread', 'shortbread'),
  ('easy-baked-treat', 'cheesecake', 'cheesecake'),
  ('easy-baked-treat', 'cheesecake', 'cheesecakes'),
  ('easy-type-pasta', 'spaghetti', 'spaghetti'),
  ('easy-type-pasta', 'macaroni', 'macaroni'),
  ('easy-type-pasta', 'lasagna', 'lasagna'),
  ('easy-type-pasta', 'lasagna', 'lasagne'),
  ('easy-type-pasta', 'penne', 'penne'),
  ('easy-type-pasta', 'ravioli', 'ravioli'),
  ('easy-type-pasta', 'fettuccine', 'fettuccine'),
  ('easy-type-pasta', 'fettuccine', 'fettucine'),
  ('easy-type-pasta', 'linguine', 'linguine'),
  ('easy-type-pasta', 'rigatoni', 'rigatoni'),
  ('easy-type-pasta', 'fusilli', 'fusilli'),
  ('easy-type-pasta', 'tortellini', 'tortellini'),
  ('easy-type-pasta', 'ziti', 'ziti'),
  ('easy-type-pasta', 'orzo', 'orzo'),
  ('easy-type-pasta', 'noodles', 'noodles'),
  ('easy-type-pasta', 'noodles', 'noodle'),
  ('easy-type-pasta', 'rotini', 'rotini'),
  ('easy-type-pasta', 'farfalle', 'farfalle'),
  ('easy-type-pasta', 'farfalle', 'bowtie'),
  ('easy-type-pasta', 'farfalle', 'bowties'),
  ('easy-type-pasta', 'vermicelli', 'vermicelli'),
  ('easy-type-pasta', 'tagliatelle', 'tagliatelle'),
  ('easy-type-pasta', 'cannelloni', 'cannelloni'),
  ('easy-type-pasta', 'gnocchi', 'gnocchi'),
  ('easy-type-pasta', 'angelhair', 'angelhair'),
  ('easy-flower', 'rose', 'rose'),
  ('easy-flower', 'rose', 'roses'),
  ('easy-flower', 'tulip', 'tulip'),
  ('easy-flower', 'tulip', 'tulips'),
  ('easy-flower', 'daisy', 'daisy'),
  ('easy-flower', 'daisy', 'daisies'),
  ('easy-flower', 'sunflower', 'sunflower'),
  ('easy-flower', 'sunflower', 'sunflowers'),
  ('easy-flower', 'lily', 'lily'),
  ('easy-flower', 'lily', 'lilies'),
  ('easy-flower', 'daffodil', 'daffodil'),
  ('easy-flower', 'daffodil', 'daffodils'),
  ('easy-flower', 'orchid', 'orchid'),
  ('easy-flower', 'orchid', 'orchids'),
  ('easy-flower', 'violet', 'violet'),
  ('easy-flower', 'violet', 'violets'),
  ('easy-flower', 'poppy', 'poppy'),
  ('easy-flower', 'poppy', 'poppies'),
  ('easy-flower', 'carnation', 'carnation'),
  ('easy-flower', 'carnation', 'carnations'),
  ('easy-flower', 'lavender', 'lavender'),
  ('easy-flower', 'marigold', 'marigold'),
  ('easy-flower', 'marigold', 'marigolds'),
  ('easy-flower', 'iris', 'iris'),
  ('easy-flower', 'iris', 'irises'),
  ('easy-flower', 'pansy', 'pansy'),
  ('easy-flower', 'pansy', 'pansies'),
  ('easy-flower', 'peony', 'peony'),
  ('easy-flower', 'peony', 'peonies'),
  ('easy-flower', 'jasmine', 'jasmine'),
  ('easy-flower', 'dandelion', 'dandelion'),
  ('easy-flower', 'dandelion', 'dandelions'),
  ('easy-flower', 'lilac', 'lilac'),
  ('easy-flower', 'lilac', 'lilacs'),
  ('easy-flower', 'petunia', 'petunia'),
  ('easy-flower', 'petunia', 'petunias'),
  ('easy-flower', 'hyacinth', 'hyacinth'),
  ('easy-flower', 'hyacinth', 'hyacinths'),
  ('easy-flower', 'lotus', 'lotus'),
  ('easy-flower', 'lotus', 'lotuses'),
  ('easy-flower', 'geranium', 'geranium'),
  ('easy-flower', 'geranium', 'geraniums'),
  ('easy-flower', 'zinnia', 'zinnia'),
  ('easy-flower', 'zinnia', 'zinnias'),
  ('easy-flower', 'hibiscus', 'hibiscus'),
  ('easy-flower', 'hibiscus', 'hibiscuses'),
  ('easy-flower', 'magnolia', 'magnolia'),
  ('easy-flower', 'magnolia', 'magnolias'),
  ('easy-flower', 'chrysanthemum', 'chrysanthemum'),
  ('easy-flower', 'chrysanthemum', 'chrysanthemums'),
  ('easy-tree', 'oak', 'oak'),
  ('easy-tree', 'oak', 'oaks'),
  ('easy-tree', 'maple', 'maple'),
  ('easy-tree', 'maple', 'maples'),
  ('easy-tree', 'pine', 'pine'),
  ('easy-tree', 'pine', 'pines'),
  ('easy-tree', 'birch', 'birch'),
  ('easy-tree', 'birch', 'birches'),
  ('easy-tree', 'palm', 'palm'),
  ('easy-tree', 'palm', 'palms'),
  ('easy-tree', 'willow', 'willow'),
  ('easy-tree', 'willow', 'willows'),
  ('easy-tree', 'elm', 'elm'),
  ('easy-tree', 'elm', 'elms'),
  ('easy-tree', 'cedar', 'cedar'),
  ('easy-tree', 'cedar', 'cedars'),
  ('easy-tree', 'apple', 'apple'),
  ('easy-tree', 'apple', 'apples'),
  ('easy-tree', 'cherry', 'cherry'),
  ('easy-tree', 'cherry', 'cherries'),
  ('easy-tree', 'fir', 'fir'),
  ('easy-tree', 'fir', 'firs'),
  ('easy-tree', 'spruce', 'spruce'),
  ('easy-tree', 'spruce', 'spruces'),
  ('easy-tree', 'redwood', 'redwood'),
  ('easy-tree', 'redwood', 'redwoods'),
  ('easy-tree', 'cypress', 'cypress'),
  ('easy-tree', 'cypress', 'cypresses'),
  ('easy-tree', 'walnut', 'walnut'),
  ('easy-tree', 'walnut', 'walnuts'),
  ('easy-tree', 'beech', 'beech'),
  ('easy-tree', 'beech', 'beeches'),
  ('easy-tree', 'ash', 'ash'),
  ('easy-tree', 'ash', 'ashes'),
  ('easy-tree', 'aspen', 'aspen'),
  ('easy-tree', 'aspen', 'aspens'),
  ('easy-tree', 'poplar', 'poplar'),
  ('easy-tree', 'poplar', 'poplars'),
  ('easy-tree', 'sycamore', 'sycamore'),
  ('easy-tree', 'sycamore', 'sycamores'),
  ('easy-tree', 'magnolia', 'magnolia'),
  ('easy-tree', 'magnolia', 'magnolias'),
  ('easy-tree', 'banyan', 'banyan'),
  ('easy-tree', 'banyan', 'banyans'),
  ('easy-tree', 'eucalyptus', 'eucalyptus'),
  ('easy-tree', 'juniper', 'juniper'),
  ('easy-tree', 'juniper', 'junipers'),
  ('easy-tree', 'hickory', 'hickory'),
  ('easy-tree', 'hickory', 'hickories'),
  ('easy-tree', 'sequoia', 'sequoia'),
  ('easy-tree', 'sequoia', 'sequoias'),
  ('easy-sport', 'soccer', 'soccer'),
  ('easy-sport', 'football', 'football'),
  ('easy-sport', 'basketball', 'basketball'),
  ('easy-sport', 'baseball', 'baseball'),
  ('easy-sport', 'tennis', 'tennis'),
  ('easy-sport', 'golf', 'golf'),
  ('easy-sport', 'hockey', 'hockey'),
  ('easy-sport', 'swimming', 'swimming'),
  ('easy-sport', 'swimming', 'swim'),
  ('easy-sport', 'volleyball', 'volleyball'),
  ('easy-sport', 'rugby', 'rugby'),
  ('easy-sport', 'cricket', 'cricket'),
  ('easy-sport', 'boxing', 'boxing'),
  ('easy-sport', 'wrestling', 'wrestling'),
  ('easy-sport', 'skiing', 'skiing'),
  ('easy-sport', 'skiing', 'ski'),
  ('easy-sport', 'running', 'running'),
  ('easy-sport', 'running', 'run'),
  ('easy-sport', 'running', 'track'),
  ('easy-sport', 'gymnastics', 'gymnastics'),
  ('easy-sport', 'cycling', 'cycling'),
  ('easy-sport', 'cycling', 'biking'),
  ('easy-sport', 'badminton', 'badminton'),
  ('easy-sport', 'softball', 'softball'),
  ('easy-sport', 'skating', 'skating'),
  ('easy-sport', 'surfing', 'surfing'),
  ('easy-sport', 'karate', 'karate'),
  ('easy-sport', 'archery', 'archery'),
  ('easy-sport', 'bowling', 'bowling'),
  ('easy-sport', 'lacrosse', 'lacrosse'),
  ('easy-sport', 'rowing', 'rowing'),
  ('easy-sport', 'fencing', 'fencing'),
  ('easy-sport', 'diving', 'diving'),
  ('easy-sport', 'snowboarding', 'snowboarding'),
  ('easy-school-subject', 'math', 'math'),
  ('easy-school-subject', 'math', 'maths'),
  ('easy-school-subject', 'math', 'mathematics'),
  ('easy-school-subject', 'science', 'science'),
  ('easy-school-subject', 'history', 'history'),
  ('easy-school-subject', 'english', 'english'),
  ('easy-school-subject', 'english', 'grammar'),
  ('easy-school-subject', 'english', 'literature'),
  ('easy-school-subject', 'art', 'art'),
  ('easy-school-subject', 'music', 'music'),
  ('easy-school-subject', 'reading', 'reading'),
  ('easy-school-subject', 'writing', 'writing'),
  ('easy-school-subject', 'geography', 'geography'),
  ('easy-school-subject', 'gym', 'gym'),
  ('easy-school-subject', 'gym', 'pe'),
  ('easy-school-subject', 'gym', 'physicaleducation'),
  ('easy-school-subject', 'spelling', 'spelling'),
  ('easy-school-subject', 'chemistry', 'chemistry'),
  ('easy-school-subject', 'biology', 'biology'),
  ('easy-school-subject', 'physics', 'physics'),
  ('easy-school-subject', 'algebra', 'algebra'),
  ('easy-school-subject', 'geometry', 'geometry'),
  ('easy-school-subject', 'drama', 'drama'),
  ('easy-school-subject', 'spanish', 'spanish'),
  ('easy-school-subject', 'french', 'french'),
  ('easy-school-subject', 'calculus', 'calculus'),
  ('easy-school-subject', 'health', 'health'),
  ('easy-school-subject', 'economics', 'economics'),
  ('easy-school-supply', 'pencil', 'pencil'),
  ('easy-school-supply', 'pencil', 'pencils'),
  ('easy-school-supply', 'pen', 'pen'),
  ('easy-school-supply', 'pen', 'pens'),
  ('easy-school-supply', 'eraser', 'eraser'),
  ('easy-school-supply', 'eraser', 'erasers'),
  ('easy-school-supply', 'ruler', 'ruler'),
  ('easy-school-supply', 'ruler', 'rulers'),
  ('easy-school-supply', 'notebook', 'notebook'),
  ('easy-school-supply', 'notebook', 'notebooks'),
  ('easy-school-supply', 'backpack', 'backpack'),
  ('easy-school-supply', 'backpack', 'backpacks'),
  ('easy-school-supply', 'backpack', 'bookbag'),
  ('easy-school-supply', 'backpack', 'bookbags'),
  ('easy-school-supply', 'crayon', 'crayon'),
  ('easy-school-supply', 'crayon', 'crayons'),
  ('easy-school-supply', 'marker', 'marker'),
  ('easy-school-supply', 'marker', 'markers'),
  ('easy-school-supply', 'glue', 'glue'),
  ('easy-school-supply', 'scissors', 'scissors'),
  ('easy-school-supply', 'paper', 'paper'),
  ('easy-school-supply', 'paper', 'papers'),
  ('easy-school-supply', 'binder', 'binder'),
  ('easy-school-supply', 'binder', 'binders'),
  ('easy-school-supply', 'folder', 'folder'),
  ('easy-school-supply', 'folder', 'folders'),
  ('easy-school-supply', 'calculator', 'calculator'),
  ('easy-school-supply', 'calculator', 'calculators'),
  ('easy-school-supply', 'highlighter', 'highlighter'),
  ('easy-school-supply', 'highlighter', 'highlighters'),
  ('easy-school-supply', 'stapler', 'stapler'),
  ('easy-school-supply', 'stapler', 'staplers'),
  ('easy-school-supply', 'tape', 'tape'),
  ('easy-school-supply', 'sharpener', 'sharpener'),
  ('easy-school-supply', 'sharpener', 'sharpeners'),
  ('easy-school-supply', 'chalk', 'chalk'),
  ('easy-school-supply', 'textbook', 'textbook'),
  ('easy-school-supply', 'textbook', 'textbooks'),
  ('easy-school-supply', 'compass', 'compass'),
  ('easy-school-supply', 'compass', 'compasses'),
  ('easy-school-supply', 'protractor', 'protractor'),
  ('easy-school-supply', 'protractor', 'protractors'),
  ('easy-school-supply', 'paperclip', 'paperclip'),
  ('easy-school-supply', 'paperclip', 'paperclips'),
  ('easy-school-supply', 'lunchbox', 'lunchbox'),
  ('easy-school-supply', 'lunchbox', 'lunchboxes'),
  ('easy-piece-furniture', 'chair', 'chair'),
  ('easy-piece-furniture', 'chair', 'chairs'),
  ('easy-piece-furniture', 'table', 'table'),
  ('easy-piece-furniture', 'table', 'tables'),
  ('easy-piece-furniture', 'couch', 'couch'),
  ('easy-piece-furniture', 'couch', 'couches'),
  ('easy-piece-furniture', 'couch', 'sofa'),
  ('easy-piece-furniture', 'couch', 'sofas'),
  ('easy-piece-furniture', 'bed', 'bed'),
  ('easy-piece-furniture', 'bed', 'beds'),
  ('easy-piece-furniture', 'desk', 'desk'),
  ('easy-piece-furniture', 'desk', 'desks'),
  ('easy-piece-furniture', 'bookshelf', 'bookshelf'),
  ('easy-piece-furniture', 'bookshelf', 'bookshelves'),
  ('easy-piece-furniture', 'bookshelf', 'shelf'),
  ('easy-piece-furniture', 'bookshelf', 'shelves'),
  ('easy-piece-furniture', 'dresser', 'dresser'),
  ('easy-piece-furniture', 'dresser', 'dressers'),
  ('easy-piece-furniture', 'stool', 'stool'),
  ('easy-piece-furniture', 'stool', 'stools'),
  ('easy-piece-furniture', 'bench', 'bench'),
  ('easy-piece-furniture', 'bench', 'benches'),
  ('easy-piece-furniture', 'cabinet', 'cabinet'),
  ('easy-piece-furniture', 'cabinet', 'cabinets'),
  ('easy-piece-furniture', 'wardrobe', 'wardrobe'),
  ('easy-piece-furniture', 'wardrobe', 'wardrobes'),
  ('easy-piece-furniture', 'nightstand', 'nightstand'),
  ('easy-piece-furniture', 'nightstand', 'nightstands'),
  ('easy-piece-furniture', 'ottoman', 'ottoman'),
  ('easy-piece-furniture', 'ottoman', 'ottomans'),
  ('easy-piece-furniture', 'recliner', 'recliner'),
  ('easy-piece-furniture', 'recliner', 'recliners'),
  ('easy-piece-furniture', 'futon', 'futon'),
  ('easy-piece-furniture', 'futon', 'futons'),
  ('easy-piece-furniture', 'crib', 'crib'),
  ('easy-piece-furniture', 'crib', 'cribs'),
  ('easy-piece-furniture', 'armchair', 'armchair'),
  ('easy-piece-furniture', 'armchair', 'armchairs'),
  ('easy-piece-furniture', 'bunkbed', 'bunkbed'),
  ('easy-piece-furniture', 'bunkbed', 'bunkbeds'),
  ('easy-kitchen', 'fridge', 'fridge'),
  ('easy-kitchen', 'fridge', 'fridges'),
  ('easy-kitchen', 'fridge', 'refrigerator'),
  ('easy-kitchen', 'fridge', 'refrigerators'),
  ('easy-kitchen', 'oven', 'oven'),
  ('easy-kitchen', 'oven', 'ovens'),
  ('easy-kitchen', 'stove', 'stove'),
  ('easy-kitchen', 'stove', 'stoves'),
  ('easy-kitchen', 'sink', 'sink'),
  ('easy-kitchen', 'sink', 'sinks'),
  ('easy-kitchen', 'microwave', 'microwave'),
  ('easy-kitchen', 'microwave', 'microwaves'),
  ('easy-kitchen', 'toaster', 'toaster'),
  ('easy-kitchen', 'toaster', 'toasters'),
  ('easy-kitchen', 'table', 'table'),
  ('easy-kitchen', 'table', 'tables'),
  ('easy-kitchen', 'chair', 'chair'),
  ('easy-kitchen', 'chair', 'chairs'),
  ('easy-kitchen', 'knife', 'knife'),
  ('easy-kitchen', 'knife', 'knives'),
  ('easy-kitchen', 'spoon', 'spoon'),
  ('easy-kitchen', 'spoon', 'spoons'),
  ('easy-kitchen', 'fork', 'fork'),
  ('easy-kitchen', 'fork', 'forks'),
  ('easy-kitchen', 'plate', 'plate'),
  ('easy-kitchen', 'plate', 'plates'),
  ('easy-kitchen', 'cup', 'cup'),
  ('easy-kitchen', 'cup', 'cups'),
  ('easy-kitchen', 'bowl', 'bowl'),
  ('easy-kitchen', 'bowl', 'bowls'),
  ('easy-kitchen', 'pan', 'pan'),
  ('easy-kitchen', 'pan', 'pans'),
  ('easy-kitchen', 'pot', 'pot'),
  ('easy-kitchen', 'pot', 'pots'),
  ('easy-kitchen', 'blender', 'blender'),
  ('easy-kitchen', 'blender', 'blenders'),
  ('easy-kitchen', 'dishwasher', 'dishwasher'),
  ('easy-kitchen', 'dishwasher', 'dishwashers'),
  ('easy-kitchen', 'cabinet', 'cabinet'),
  ('easy-kitchen', 'cabinet', 'cabinets'),
  ('easy-kitchen', 'counter', 'counter'),
  ('easy-kitchen', 'counter', 'counters'),
  ('easy-kitchen', 'kettle', 'kettle'),
  ('easy-kitchen', 'kettle', 'kettles'),
  ('easy-kitchen', 'mixer', 'mixer'),
  ('easy-kitchen', 'mixer', 'mixers'),
  ('easy-kitchen', 'freezer', 'freezer'),
  ('easy-kitchen', 'freezer', 'freezers'),
  ('easy-kitchen', 'drawer', 'drawer'),
  ('easy-kitchen', 'drawer', 'drawers'),
  ('easy-kitchen', 'whisk', 'whisk'),
  ('easy-kitchen', 'whisk', 'whisks'),
  ('easy-kitchen', 'spatula', 'spatula'),
  ('easy-kitchen', 'spatula', 'spatulas'),
  ('easy-bathroom', 'sink', 'sink'),
  ('easy-bathroom', 'sink', 'sinks'),
  ('easy-bathroom', 'toilet', 'toilet'),
  ('easy-bathroom', 'toilet', 'toilets'),
  ('easy-bathroom', 'tub', 'tub'),
  ('easy-bathroom', 'tub', 'tubs'),
  ('easy-bathroom', 'tub', 'bathtub'),
  ('easy-bathroom', 'tub', 'bathtubs'),
  ('easy-bathroom', 'shower', 'shower'),
  ('easy-bathroom', 'shower', 'showers'),
  ('easy-bathroom', 'mirror', 'mirror'),
  ('easy-bathroom', 'mirror', 'mirrors'),
  ('easy-bathroom', 'towel', 'towel'),
  ('easy-bathroom', 'towel', 'towels'),
  ('easy-bathroom', 'soap', 'soap'),
  ('easy-bathroom', 'toothbrush', 'toothbrush'),
  ('easy-bathroom', 'toothbrush', 'toothbrushes'),
  ('easy-bathroom', 'toothpaste', 'toothpaste'),
  ('easy-bathroom', 'shampoo', 'shampoo'),
  ('easy-bathroom', 'comb', 'comb'),
  ('easy-bathroom', 'comb', 'combs'),
  ('easy-bathroom', 'brush', 'brush'),
  ('easy-bathroom', 'brush', 'brushes'),
  ('easy-bathroom', 'faucet', 'faucet'),
  ('easy-bathroom', 'faucet', 'faucets'),
  ('easy-bathroom', 'plunger', 'plunger'),
  ('easy-bathroom', 'plunger', 'plungers'),
  ('easy-bathroom', 'razor', 'razor'),
  ('easy-bathroom', 'razor', 'razors'),
  ('easy-bathroom', 'floss', 'floss'),
  ('easy-bathroom', 'scale', 'scale'),
  ('easy-bathroom', 'scale', 'scales'),
  ('easy-bathroom', 'curtain', 'curtain'),
  ('easy-bathroom', 'curtain', 'curtains'),
  ('easy-bathroom', 'rug', 'rug'),
  ('easy-bathroom', 'rug', 'rugs'),
  ('easy-bathroom', 'conditioner', 'conditioner'),
  ('easy-bathroom', 'lotion', 'lotion'),
  ('easy-bathroom', 'lotion', 'lotions'),
  ('easy-bathroom', 'hairdryer', 'hairdryer'),
  ('easy-bathroom', 'hairdryer', 'hairdryers'),
  ('easy-bathroom', 'tissue', 'tissue'),
  ('easy-bathroom', 'tissue', 'tissues'),
  ('easy-tool', 'hammer', 'hammer'),
  ('easy-tool', 'hammer', 'hammers'),
  ('easy-tool', 'screwdriver', 'screwdriver'),
  ('easy-tool', 'screwdriver', 'screwdrivers'),
  ('easy-tool', 'wrench', 'wrench'),
  ('easy-tool', 'wrench', 'wrenches'),
  ('easy-tool', 'saw', 'saw'),
  ('easy-tool', 'saw', 'saws'),
  ('easy-tool', 'saw', 'hacksaw'),
  ('easy-tool', 'saw', 'hacksaws'),
  ('easy-tool', 'drill', 'drill'),
  ('easy-tool', 'drill', 'drills'),
  ('easy-tool', 'pliers', 'pliers'),
  ('easy-tool', 'pliers', 'plier'),
  ('easy-tool', 'shovel', 'shovel'),
  ('easy-tool', 'shovel', 'shovels'),
  ('easy-tool', 'rake', 'rake'),
  ('easy-tool', 'rake', 'rakes'),
  ('easy-tool', 'axe', 'axe'),
  ('easy-tool', 'axe', 'axes'),
  ('easy-tool', 'axe', 'ax'),
  ('easy-tool', 'chisel', 'chisel'),
  ('easy-tool', 'chisel', 'chisels'),
  ('easy-tool', 'level', 'level'),
  ('easy-tool', 'level', 'levels'),
  ('easy-tool', 'ladder', 'ladder'),
  ('easy-tool', 'ladder', 'ladders'),
  ('easy-tool', 'wheelbarrow', 'wheelbarrow'),
  ('easy-tool', 'wheelbarrow', 'wheelbarrows'),
  ('easy-tool', 'hoe', 'hoe'),
  ('easy-tool', 'hoe', 'hoes'),
  ('easy-tool', 'crowbar', 'crowbar'),
  ('easy-tool', 'crowbar', 'crowbars'),
  ('easy-tool', 'sander', 'sander'),
  ('easy-tool', 'sander', 'sanders'),
  ('easy-tool', 'file', 'file'),
  ('easy-tool', 'file', 'files'),
  ('easy-tool', 'mallet', 'mallet'),
  ('easy-tool', 'mallet', 'mallets'),
  ('easy-tool', 'tape', 'tape'),
  ('easy-tool', 'tape', 'tapemeasure'),
  ('easy-tool', 'clamp', 'clamp'),
  ('easy-tool', 'clamp', 'clamps'),
  ('easy-tool', 'chainsaw', 'chainsaw'),
  ('easy-tool', 'chainsaw', 'chainsaws'),
  ('easy-musical-instrument', 'piano', 'piano'),
  ('easy-musical-instrument', 'piano', 'pianos'),
  ('easy-musical-instrument', 'guitar', 'guitar'),
  ('easy-musical-instrument', 'guitar', 'guitars'),
  ('easy-musical-instrument', 'drums', 'drums'),
  ('easy-musical-instrument', 'drums', 'drum'),
  ('easy-musical-instrument', 'violin', 'violin'),
  ('easy-musical-instrument', 'violin', 'violins'),
  ('easy-musical-instrument', 'trumpet', 'trumpet'),
  ('easy-musical-instrument', 'trumpet', 'trumpets'),
  ('easy-musical-instrument', 'flute', 'flute'),
  ('easy-musical-instrument', 'flute', 'flutes'),
  ('easy-musical-instrument', 'saxophone', 'saxophone'),
  ('easy-musical-instrument', 'saxophone', 'saxophones'),
  ('easy-musical-instrument', 'saxophone', 'sax'),
  ('easy-musical-instrument', 'saxophone', 'saxes'),
  ('easy-musical-instrument', 'clarinet', 'clarinet'),
  ('easy-musical-instrument', 'clarinet', 'clarinets'),
  ('easy-musical-instrument', 'trombone', 'trombone'),
  ('easy-musical-instrument', 'trombone', 'trombones'),
  ('easy-musical-instrument', 'harp', 'harp'),
  ('easy-musical-instrument', 'harp', 'harps'),
  ('easy-musical-instrument', 'cello', 'cello'),
  ('easy-musical-instrument', 'cello', 'cellos'),
  ('easy-musical-instrument', 'bass', 'bass'),
  ('easy-musical-instrument', 'bass', 'basses'),
  ('easy-musical-instrument', 'tuba', 'tuba'),
  ('easy-musical-instrument', 'tuba', 'tubas'),
  ('easy-musical-instrument', 'banjo', 'banjo'),
  ('easy-musical-instrument', 'banjo', 'banjos'),
  ('easy-musical-instrument', 'ukulele', 'ukulele'),
  ('easy-musical-instrument', 'ukulele', 'ukuleles'),
  ('easy-musical-instrument', 'xylophone', 'xylophone'),
  ('easy-musical-instrument', 'xylophone', 'xylophones'),
  ('easy-musical-instrument', 'accordion', 'accordion'),
  ('easy-musical-instrument', 'accordion', 'accordions'),
  ('easy-musical-instrument', 'harmonica', 'harmonica'),
  ('easy-musical-instrument', 'harmonica', 'harmonicas'),
  ('easy-musical-instrument', 'oboe', 'oboe'),
  ('easy-musical-instrument', 'oboe', 'oboes'),
  ('easy-musical-instrument', 'bagpipes', 'bagpipes'),
  ('easy-musical-instrument', 'bagpipes', 'bagpipe'),
  ('easy-musical-instrument', 'keyboard', 'keyboard'),
  ('easy-musical-instrument', 'keyboard', 'keyboards'),
  ('easy-musical-instrument', 'tambourine', 'tambourine'),
  ('easy-musical-instrument', 'tambourine', 'tambourines'),
  ('easy-musical-instrument', 'triangle', 'triangle'),
  ('easy-musical-instrument', 'triangle', 'triangles'),
  ('easy-musical-instrument', 'recorder', 'recorder'),
  ('easy-musical-instrument', 'recorder', 'recorders'),
  ('easy-musical-instrument', 'bassoon', 'bassoon'),
  ('easy-musical-instrument', 'bassoon', 'bassoons'),
  ('easy-musical-instrument', 'organ', 'organ'),
  ('easy-musical-instrument', 'organ', 'organs'),
  ('easy-musical-instrument', 'viola', 'viola'),
  ('easy-musical-instrument', 'viola', 'violas'),
  ('easy-musical-instrument', 'maracas', 'maracas'),
  ('easy-musical-instrument', 'cymbals', 'cymbals'),
  ('easy-musical-instrument', 'cymbals', 'cymbal'),
  ('easy-type-music', 'rock', 'rock'),
  ('easy-type-music', 'pop', 'pop'),
  ('easy-type-music', 'jazz', 'jazz'),
  ('easy-type-music', 'country', 'country'),
  ('easy-type-music', 'classical', 'classical'),
  ('easy-type-music', 'rap', 'rap'),
  ('easy-type-music', 'blues', 'blues'),
  ('easy-type-music', 'reggae', 'reggae'),
  ('easy-type-music', 'metal', 'metal'),
  ('easy-type-music', 'folk', 'folk'),
  ('easy-type-music', 'disco', 'disco'),
  ('easy-type-music', 'opera', 'opera'),
  ('easy-type-music', 'hiphop', 'hiphop'),
  ('easy-type-music', 'punk', 'punk'),
  ('easy-type-music', 'soul', 'soul'),
  ('easy-type-music', 'techno', 'techno'),
  ('easy-type-music', 'funk', 'funk'),
  ('easy-type-music', 'gospel', 'gospel'),
  ('easy-type-music', 'latin', 'latin'),
  ('easy-type-music', 'electronic', 'electronic'),
  ('easy-type-music', 'electronic', 'edm'),
  ('easy-type-music', 'rnb', 'rnb'),
  ('easy-vehicle', 'car', 'car'),
  ('easy-vehicle', 'car', 'cars'),
  ('easy-vehicle', 'bus', 'bus'),
  ('easy-vehicle', 'bus', 'buses'),
  ('easy-vehicle', 'train', 'train'),
  ('easy-vehicle', 'train', 'trains'),
  ('easy-vehicle', 'plane', 'plane'),
  ('easy-vehicle', 'plane', 'planes'),
  ('easy-vehicle', 'plane', 'airplane'),
  ('easy-vehicle', 'plane', 'airplanes'),
  ('easy-vehicle', 'plane', 'jet'),
  ('easy-vehicle', 'plane', 'jets'),
  ('easy-vehicle', 'boat', 'boat'),
  ('easy-vehicle', 'boat', 'boats'),
  ('easy-vehicle', 'bike', 'bike'),
  ('easy-vehicle', 'bike', 'bikes'),
  ('easy-vehicle', 'bike', 'bicycle'),
  ('easy-vehicle', 'bike', 'bicycles'),
  ('easy-vehicle', 'truck', 'truck'),
  ('easy-vehicle', 'truck', 'trucks'),
  ('easy-vehicle', 'motorcycle', 'motorcycle'),
  ('easy-vehicle', 'motorcycle', 'motorcycles'),
  ('easy-vehicle', 'helicopter', 'helicopter'),
  ('easy-vehicle', 'helicopter', 'helicopters'),
  ('easy-vehicle', 'ship', 'ship'),
  ('easy-vehicle', 'ship', 'ships'),
  ('easy-vehicle', 'subway', 'subway'),
  ('easy-vehicle', 'subway', 'subways'),
  ('easy-vehicle', 'taxi', 'taxi'),
  ('easy-vehicle', 'taxi', 'taxis'),
  ('easy-vehicle', 'taxi', 'cab'),
  ('easy-vehicle', 'taxi', 'cabs'),
  ('easy-vehicle', 'van', 'van'),
  ('easy-vehicle', 'van', 'vans'),
  ('easy-vehicle', 'scooter', 'scooter'),
  ('easy-vehicle', 'scooter', 'scooters'),
  ('easy-vehicle', 'tractor', 'tractor'),
  ('easy-vehicle', 'tractor', 'tractors'),
  ('easy-vehicle', 'ambulance', 'ambulance'),
  ('easy-vehicle', 'ambulance', 'ambulances'),
  ('easy-vehicle', 'submarine', 'submarine'),
  ('easy-vehicle', 'submarine', 'submarines'),
  ('easy-vehicle', 'rocket', 'rocket'),
  ('easy-vehicle', 'rocket', 'rockets'),
  ('easy-vehicle', 'skateboard', 'skateboard'),
  ('easy-vehicle', 'skateboard', 'skateboards'),
  ('easy-vehicle', 'wagon', 'wagon'),
  ('easy-vehicle', 'wagon', 'wagons'),
  ('easy-vehicle', 'canoe', 'canoe'),
  ('easy-vehicle', 'canoe', 'canoes'),
  ('easy-vehicle', 'tram', 'tram'),
  ('easy-vehicle', 'tram', 'trams'),
  ('easy-vehicle', 'jeep', 'jeep'),
  ('easy-vehicle', 'jeep', 'jeeps'),
  ('easy-vehicle', 'limo', 'limo'),
  ('easy-vehicle', 'limo', 'limos'),
  ('easy-vehicle', 'limo', 'limousine'),
  ('easy-vehicle', 'limo', 'limousines'),
  ('easy-vehicle', 'ferry', 'ferry'),
  ('easy-vehicle', 'ferry', 'ferries'),
  ('easy-vehicle', 'firetruck', 'firetruck'),
  ('easy-vehicle', 'firetruck', 'firetrucks'),
  ('easy-vehicle', 'sled', 'sled'),
  ('easy-vehicle', 'sled', 'sleds'),
  ('easy-vehicle', 'trolley', 'trolley'),
  ('easy-vehicle', 'trolley', 'trolleys'),
  ('easy-part-car', 'wheel', 'wheel'),
  ('easy-part-car', 'wheel', 'wheels'),
  ('easy-part-car', 'tire', 'tire'),
  ('easy-part-car', 'tire', 'tires'),
  ('easy-part-car', 'door', 'door'),
  ('easy-part-car', 'door', 'doors'),
  ('easy-part-car', 'window', 'window'),
  ('easy-part-car', 'window', 'windows'),
  ('easy-part-car', 'seat', 'seat'),
  ('easy-part-car', 'seat', 'seats'),
  ('easy-part-car', 'engine', 'engine'),
  ('easy-part-car', 'engine', 'engines'),
  ('easy-part-car', 'mirror', 'mirror'),
  ('easy-part-car', 'mirror', 'mirrors'),
  ('easy-part-car', 'trunk', 'trunk'),
  ('easy-part-car', 'trunk', 'trunks'),
  ('easy-part-car', 'hood', 'hood'),
  ('easy-part-car', 'hood', 'hoods'),
  ('easy-part-car', 'bumper', 'bumper'),
  ('easy-part-car', 'bumper', 'bumpers'),
  ('easy-part-car', 'headlight', 'headlight'),
  ('easy-part-car', 'headlight', 'headlights'),
  ('easy-part-car', 'brake', 'brake'),
  ('easy-part-car', 'brake', 'brakes'),
  ('easy-part-car', 'horn', 'horn'),
  ('easy-part-car', 'horn', 'horns'),
  ('easy-part-car', 'radio', 'radio'),
  ('easy-part-car', 'radio', 'radios'),
  ('easy-part-car', 'seatbelt', 'seatbelt'),
  ('easy-part-car', 'seatbelt', 'seatbelts'),
  ('easy-part-car', 'dashboard', 'dashboard'),
  ('easy-part-car', 'dashboard', 'dashboards'),
  ('easy-part-car', 'pedal', 'pedal'),
  ('easy-part-car', 'pedal', 'pedals'),
  ('easy-part-car', 'windshield', 'windshield'),
  ('easy-part-car', 'windshield', 'windshields'),
  ('easy-part-car', 'wiper', 'wiper'),
  ('easy-part-car', 'wiper', 'wipers'),
  ('easy-part-car', 'battery', 'battery'),
  ('easy-part-car', 'battery', 'batteries'),
  ('easy-type-weather', 'rain', 'rain'),
  ('easy-type-weather', 'snow', 'snow'),
  ('easy-type-weather', 'sun', 'sun'),
  ('easy-type-weather', 'sun', 'sunny'),
  ('easy-type-weather', 'sun', 'sunshine'),
  ('easy-type-weather', 'wind', 'wind'),
  ('easy-type-weather', 'wind', 'windy'),
  ('easy-type-weather', 'cloud', 'cloud'),
  ('easy-type-weather', 'cloud', 'cloudy'),
  ('easy-type-weather', 'cloud', 'clouds'),
  ('easy-type-weather', 'storm', 'storm'),
  ('easy-type-weather', 'storm', 'storms'),
  ('easy-type-weather', 'storm', 'stormy'),
  ('easy-type-weather', 'fog', 'fog'),
  ('easy-type-weather', 'fog', 'foggy'),
  ('easy-type-weather', 'hail', 'hail'),
  ('easy-type-weather', 'thunder', 'thunder'),
  ('easy-type-weather', 'lightning', 'lightning'),
  ('easy-type-weather', 'tornado', 'tornado'),
  ('easy-type-weather', 'tornado', 'tornados'),
  ('easy-type-weather', 'tornado', 'tornadoes'),
  ('easy-type-weather', 'tornado', 'twister'),
  ('easy-type-weather', 'tornado', 'twisters'),
  ('easy-type-weather', 'hurricane', 'hurricane'),
  ('easy-type-weather', 'hurricane', 'hurricanes'),
  ('easy-type-weather', 'drizzle', 'drizzle'),
  ('easy-type-weather', 'sleet', 'sleet'),
  ('easy-type-weather', 'blizzard', 'blizzard'),
  ('easy-type-weather', 'blizzard', 'blizzards'),
  ('easy-type-weather', 'heat', 'heat'),
  ('easy-type-weather', 'frost', 'frost'),
  ('easy-type-weather', 'mist', 'mist'),
  ('easy-type-weather', 'mist', 'misty'),
  ('easy-type-weather', 'humidity', 'humidity'),
  ('easy-type-weather', 'humidity', 'humid'),
  ('easy-type-weather', 'breeze', 'breeze'),
  ('easy-type-weather', 'thunderstorm', 'thunderstorm'),
  ('easy-type-weather', 'thunderstorm', 'thunderstorms'),
  ('easy-month-year', 'january', 'january'),
  ('easy-month-year', 'january', 'jan'),
  ('easy-month-year', 'february', 'february'),
  ('easy-month-year', 'february', 'feb'),
  ('easy-month-year', 'march', 'march'),
  ('easy-month-year', 'march', 'mar'),
  ('easy-month-year', 'april', 'april'),
  ('easy-month-year', 'april', 'apr'),
  ('easy-month-year', 'may', 'may'),
  ('easy-month-year', 'june', 'june'),
  ('easy-month-year', 'june', 'jun'),
  ('easy-month-year', 'july', 'july'),
  ('easy-month-year', 'july', 'jul'),
  ('easy-month-year', 'august', 'august'),
  ('easy-month-year', 'august', 'aug'),
  ('easy-month-year', 'september', 'september'),
  ('easy-month-year', 'september', 'sept'),
  ('easy-month-year', 'september', 'sep'),
  ('easy-month-year', 'october', 'october'),
  ('easy-month-year', 'october', 'oct'),
  ('easy-month-year', 'november', 'november'),
  ('easy-month-year', 'november', 'nov'),
  ('easy-month-year', 'december', 'december'),
  ('easy-month-year', 'december', 'dec'),
  ('easy-body-part', 'head', 'head'),
  ('easy-body-part', 'head', 'heads'),
  ('easy-body-part', 'arm', 'arm'),
  ('easy-body-part', 'arm', 'arms'),
  ('easy-body-part', 'leg', 'leg'),
  ('easy-body-part', 'leg', 'legs'),
  ('easy-body-part', 'hand', 'hand'),
  ('easy-body-part', 'hand', 'hands'),
  ('easy-body-part', 'foot', 'foot'),
  ('easy-body-part', 'foot', 'feet'),
  ('easy-body-part', 'eye', 'eye'),
  ('easy-body-part', 'eye', 'eyes'),
  ('easy-body-part', 'ear', 'ear'),
  ('easy-body-part', 'ear', 'ears'),
  ('easy-body-part', 'nose', 'nose'),
  ('easy-body-part', 'nose', 'noses'),
  ('easy-body-part', 'mouth', 'mouth'),
  ('easy-body-part', 'mouth', 'mouths'),
  ('easy-body-part', 'finger', 'finger'),
  ('easy-body-part', 'finger', 'fingers'),
  ('easy-body-part', 'toe', 'toe'),
  ('easy-body-part', 'toe', 'toes'),
  ('easy-body-part', 'knee', 'knee'),
  ('easy-body-part', 'knee', 'knees'),
  ('easy-body-part', 'elbow', 'elbow'),
  ('easy-body-part', 'elbow', 'elbows'),
  ('easy-body-part', 'shoulder', 'shoulder'),
  ('easy-body-part', 'shoulder', 'shoulders'),
  ('easy-body-part', 'neck', 'neck'),
  ('easy-body-part', 'neck', 'necks'),
  ('easy-body-part', 'back', 'back'),
  ('easy-body-part', 'back', 'backs'),
  ('easy-body-part', 'stomach', 'stomach'),
  ('easy-body-part', 'stomach', 'stomachs'),
  ('easy-body-part', 'stomach', 'belly'),
  ('easy-body-part', 'stomach', 'bellies'),
  ('easy-body-part', 'stomach', 'tummy'),
  ('easy-body-part', 'stomach', 'tummies'),
  ('easy-body-part', 'chest', 'chest'),
  ('easy-body-part', 'chest', 'chests'),
  ('easy-body-part', 'hair', 'hair'),
  ('easy-body-part', 'teeth', 'teeth'),
  ('easy-body-part', 'teeth', 'tooth'),
  ('easy-body-part', 'tongue', 'tongue'),
  ('easy-body-part', 'tongue', 'tongues'),
  ('easy-body-part', 'face', 'face'),
  ('easy-body-part', 'face', 'faces'),
  ('easy-body-part', 'hip', 'hip'),
  ('easy-body-part', 'hip', 'hips'),
  ('easy-body-part', 'ankle', 'ankle'),
  ('easy-body-part', 'ankle', 'ankles'),
  ('easy-body-part', 'wrist', 'wrist'),
  ('easy-body-part', 'wrist', 'wrists'),
  ('easy-body-part', 'thumb', 'thumb'),
  ('easy-body-part', 'thumb', 'thumbs'),
  ('easy-body-part', 'chin', 'chin'),
  ('easy-body-part', 'chin', 'chins'),
  ('easy-body-part', 'lip', 'lip'),
  ('easy-body-part', 'lip', 'lips'),
  ('easy-body-part', 'cheek', 'cheek'),
  ('easy-body-part', 'cheek', 'cheeks'),
  ('easy-item-clothing', 'shirt', 'shirt'),
  ('easy-item-clothing', 'shirt', 'shirts'),
  ('easy-item-clothing', 'shirt', 'tshirt'),
  ('easy-item-clothing', 'shirt', 'tshirts'),
  ('easy-item-clothing', 'pants', 'pants'),
  ('easy-item-clothing', 'pants', 'trousers'),
  ('easy-item-clothing', 'shoes', 'shoes'),
  ('easy-item-clothing', 'shoes', 'shoe'),
  ('easy-item-clothing', 'shoes', 'sneakers'),
  ('easy-item-clothing', 'shoes', 'sneaker'),
  ('easy-item-clothing', 'socks', 'socks'),
  ('easy-item-clothing', 'socks', 'sock'),
  ('easy-item-clothing', 'hat', 'hat'),
  ('easy-item-clothing', 'hat', 'hats'),
  ('easy-item-clothing', 'hat', 'cap'),
  ('easy-item-clothing', 'hat', 'caps'),
  ('easy-item-clothing', 'jacket', 'jacket'),
  ('easy-item-clothing', 'jacket', 'jackets'),
  ('easy-item-clothing', 'dress', 'dress'),
  ('easy-item-clothing', 'dress', 'dresses'),
  ('easy-item-clothing', 'skirt', 'skirt'),
  ('easy-item-clothing', 'skirt', 'skirts'),
  ('easy-item-clothing', 'coat', 'coat'),
  ('easy-item-clothing', 'coat', 'coats'),
  ('easy-item-clothing', 'gloves', 'gloves'),
  ('easy-item-clothing', 'gloves', 'glove'),
  ('easy-item-clothing', 'scarf', 'scarf'),
  ('easy-item-clothing', 'scarf', 'scarves'),
  ('easy-item-clothing', 'shorts', 'shorts'),
  ('easy-item-clothing', 'sweater', 'sweater'),
  ('easy-item-clothing', 'sweater', 'sweaters'),
  ('easy-item-clothing', 'jeans', 'jeans'),
  ('easy-item-clothing', 'boots', 'boots'),
  ('easy-item-clothing', 'boots', 'boot'),
  ('easy-item-clothing', 'belt', 'belt'),
  ('easy-item-clothing', 'belt', 'belts'),
  ('easy-item-clothing', 'tie', 'tie'),
  ('easy-item-clothing', 'tie', 'ties'),
  ('easy-item-clothing', 'pajamas', 'pajamas'),
  ('easy-item-clothing', 'pajamas', 'pjs'),
  ('easy-item-clothing', 'sandals', 'sandals'),
  ('easy-item-clothing', 'sandals', 'sandal'),
  ('easy-item-clothing', 'hoodie', 'hoodie'),
  ('easy-item-clothing', 'hoodie', 'hoodies'),
  ('easy-item-clothing', 'underwear', 'underwear'),
  ('easy-item-clothing', 'mittens', 'mittens'),
  ('easy-item-clothing', 'mittens', 'mitten'),
  ('easy-item-clothing', 'vest', 'vest'),
  ('easy-item-clothing', 'vest', 'vests'),
  ('easy-item-clothing', 'suit', 'suit'),
  ('easy-item-clothing', 'suit', 'suits'),
  ('easy-item-clothing', 'blouse', 'blouse'),
  ('easy-item-clothing', 'blouse', 'blouses'),
  ('easy-item-clothing', 'leggings', 'leggings'),
  ('easy-item-clothing', 'cardigan', 'cardigan'),
  ('easy-item-clothing', 'cardigan', 'cardigans'),
  ('easy-common-job', 'doctor', 'doctor'),
  ('easy-common-job', 'doctor', 'doctors'),
  ('easy-common-job', 'teacher', 'teacher'),
  ('easy-common-job', 'teacher', 'teachers'),
  ('easy-common-job', 'nurse', 'nurse'),
  ('easy-common-job', 'nurse', 'nurses'),
  ('easy-common-job', 'firefighter', 'firefighter'),
  ('easy-common-job', 'firefighter', 'firefighters'),
  ('easy-common-job', 'police', 'police'),
  ('easy-common-job', 'police', 'policeman'),
  ('easy-common-job', 'police', 'policemen'),
  ('easy-common-job', 'police', 'policewoman'),
  ('easy-common-job', 'police', 'cop'),
  ('easy-common-job', 'police', 'cops'),
  ('easy-common-job', 'police', 'officer'),
  ('easy-common-job', 'police', 'officers'),
  ('easy-common-job', 'farmer', 'farmer'),
  ('easy-common-job', 'farmer', 'farmers'),
  ('easy-common-job', 'chef', 'chef'),
  ('easy-common-job', 'chef', 'chefs'),
  ('easy-common-job', 'pilot', 'pilot'),
  ('easy-common-job', 'pilot', 'pilots'),
  ('easy-common-job', 'lawyer', 'lawyer'),
  ('easy-common-job', 'lawyer', 'lawyers'),
  ('easy-common-job', 'engineer', 'engineer'),
  ('easy-common-job', 'engineer', 'engineers'),
  ('easy-common-job', 'dentist', 'dentist'),
  ('easy-common-job', 'dentist', 'dentists'),
  ('easy-common-job', 'plumber', 'plumber'),
  ('easy-common-job', 'plumber', 'plumbers'),
  ('easy-common-job', 'carpenter', 'carpenter'),
  ('easy-common-job', 'carpenter', 'carpenters'),
  ('easy-common-job', 'artist', 'artist'),
  ('easy-common-job', 'artist', 'artists'),
  ('easy-common-job', 'singer', 'singer'),
  ('easy-common-job', 'singer', 'singers'),
  ('easy-common-job', 'actor', 'actor'),
  ('easy-common-job', 'actor', 'actors'),
  ('easy-common-job', 'driver', 'driver'),
  ('easy-common-job', 'driver', 'drivers'),
  ('easy-common-job', 'cashier', 'cashier'),
  ('easy-common-job', 'cashier', 'cashiers'),
  ('easy-common-job', 'mechanic', 'mechanic'),
  ('easy-common-job', 'mechanic', 'mechanics'),
  ('easy-common-job', 'builder', 'builder'),
  ('easy-common-job', 'builder', 'builders'),
  ('easy-common-job', 'scientist', 'scientist'),
  ('easy-common-job', 'scientist', 'scientists'),
  ('easy-common-job', 'librarian', 'librarian'),
  ('easy-common-job', 'librarian', 'librarians'),
  ('easy-common-job', 'baker', 'baker'),
  ('easy-common-job', 'baker', 'bakers'),
  ('easy-common-job', 'barber', 'barber'),
  ('easy-common-job', 'barber', 'barbers'),
  ('easy-common-job', 'soldier', 'soldier'),
  ('easy-common-job', 'soldier', 'soldiers'),
  ('easy-common-job', 'janitor', 'janitor'),
  ('easy-common-job', 'janitor', 'janitors'),
  ('easy-common-job', 'electrician', 'electrician'),
  ('easy-common-job', 'electrician', 'electricians'),
  ('easy-common-job', 'waiter', 'waiter'),
  ('easy-common-job', 'waiter', 'waiters'),
  ('easy-common-job', 'waiter', 'waitress'),
  ('easy-common-job', 'waiter', 'waitresses'),
  ('easy-shape', 'circle', 'circle'),
  ('easy-shape', 'circle', 'circles'),
  ('easy-shape', 'square', 'square'),
  ('easy-shape', 'square', 'squares'),
  ('easy-shape', 'triangle', 'triangle'),
  ('easy-shape', 'triangle', 'triangles'),
  ('easy-shape', 'rectangle', 'rectangle'),
  ('easy-shape', 'rectangle', 'rectangles'),
  ('easy-shape', 'oval', 'oval'),
  ('easy-shape', 'oval', 'ovals'),
  ('easy-shape', 'star', 'star'),
  ('easy-shape', 'star', 'stars'),
  ('easy-shape', 'heart', 'heart'),
  ('easy-shape', 'heart', 'hearts'),
  ('easy-shape', 'diamond', 'diamond'),
  ('easy-shape', 'diamond', 'diamonds'),
  ('easy-shape', 'pentagon', 'pentagon'),
  ('easy-shape', 'pentagon', 'pentagons'),
  ('easy-shape', 'hexagon', 'hexagon'),
  ('easy-shape', 'hexagon', 'hexagons'),
  ('easy-shape', 'octagon', 'octagon'),
  ('easy-shape', 'octagon', 'octagons'),
  ('easy-shape', 'cube', 'cube'),
  ('easy-shape', 'cube', 'cubes'),
  ('easy-shape', 'sphere', 'sphere'),
  ('easy-shape', 'sphere', 'spheres'),
  ('easy-shape', 'cone', 'cone'),
  ('easy-shape', 'cone', 'cones'),
  ('easy-shape', 'cylinder', 'cylinder'),
  ('easy-shape', 'cylinder', 'cylinders'),
  ('easy-shape', 'pyramid', 'pyramid'),
  ('easy-shape', 'pyramid', 'pyramids'),
  ('easy-shape', 'crescent', 'crescent'),
  ('easy-shape', 'crescent', 'crescents'),
  ('easy-shape', 'rhombus', 'rhombus'),
  ('easy-shape', 'rhombus', 'rhombuses'),
  ('easy-shape', 'trapezoid', 'trapezoid'),
  ('easy-shape', 'trapezoid', 'trapezoids'),
  ('easy-shape', 'cross', 'cross'),
  ('easy-shape', 'cross', 'crosses'),
  ('easy-shape', 'spiral', 'spiral'),
  ('easy-shape', 'spiral', 'spirals'),
  ('easy-shape', 'arrow', 'arrow'),
  ('easy-shape', 'arrow', 'arrows'),
  ('easy-family-member', 'mother', 'mother'),
  ('easy-family-member', 'mother', 'mothers'),
  ('easy-family-member', 'mother', 'mom'),
  ('easy-family-member', 'mother', 'moms'),
  ('easy-family-member', 'mother', 'mommy'),
  ('easy-family-member', 'mother', 'mama'),
  ('easy-family-member', 'mother', 'mum'),
  ('easy-family-member', 'mother', 'mums'),
  ('easy-family-member', 'father', 'father'),
  ('easy-family-member', 'father', 'fathers'),
  ('easy-family-member', 'father', 'dad'),
  ('easy-family-member', 'father', 'dads'),
  ('easy-family-member', 'father', 'daddy'),
  ('easy-family-member', 'father', 'papa'),
  ('easy-family-member', 'sister', 'sister'),
  ('easy-family-member', 'sister', 'sisters'),
  ('easy-family-member', 'brother', 'brother'),
  ('easy-family-member', 'brother', 'brothers'),
  ('easy-family-member', 'grandmother', 'grandmother'),
  ('easy-family-member', 'grandmother', 'grandmothers'),
  ('easy-family-member', 'grandmother', 'grandma'),
  ('easy-family-member', 'grandmother', 'grandmas'),
  ('easy-family-member', 'grandmother', 'granny'),
  ('easy-family-member', 'grandmother', 'nana'),
  ('easy-family-member', 'grandfather', 'grandfather'),
  ('easy-family-member', 'grandfather', 'grandfathers'),
  ('easy-family-member', 'grandfather', 'grandpa'),
  ('easy-family-member', 'grandfather', 'grandpas'),
  ('easy-family-member', 'grandfather', 'granddad'),
  ('easy-family-member', 'grandfather', 'papaw'),
  ('easy-family-member', 'aunt', 'aunt'),
  ('easy-family-member', 'aunt', 'aunts'),
  ('easy-family-member', 'uncle', 'uncle'),
  ('easy-family-member', 'uncle', 'uncles'),
  ('easy-family-member', 'cousin', 'cousin'),
  ('easy-family-member', 'cousin', 'cousins'),
  ('easy-family-member', 'son', 'son'),
  ('easy-family-member', 'son', 'sons'),
  ('easy-family-member', 'daughter', 'daughter'),
  ('easy-family-member', 'daughter', 'daughters'),
  ('easy-family-member', 'niece', 'niece'),
  ('easy-family-member', 'niece', 'nieces'),
  ('easy-family-member', 'nephew', 'nephew'),
  ('easy-family-member', 'nephew', 'nephews'),
  ('easy-family-member', 'wife', 'wife'),
  ('easy-family-member', 'wife', 'wives'),
  ('easy-family-member', 'husband', 'husband'),
  ('easy-family-member', 'husband', 'husbands'),
  ('easy-family-member', 'parent', 'parent'),
  ('easy-family-member', 'parent', 'parents'),
  ('easy-family-member', 'child', 'child'),
  ('easy-family-member', 'child', 'children'),
  ('easy-family-member', 'twin', 'twin'),
  ('easy-family-member', 'twin', 'twins'),
  ('easy-feeling', 'happy', 'happy'),
  ('easy-feeling', 'sad', 'sad'),
  ('easy-feeling', 'angry', 'angry'),
  ('easy-feeling', 'angry', 'mad'),
  ('easy-feeling', 'scared', 'scared'),
  ('easy-feeling', 'scared', 'afraid'),
  ('easy-feeling', 'scared', 'frightened'),
  ('easy-feeling', 'excited', 'excited'),
  ('easy-feeling', 'tired', 'tired'),
  ('easy-feeling', 'tired', 'sleepy'),
  ('easy-feeling', 'nervous', 'nervous'),
  ('easy-feeling', 'nervous', 'anxious'),
  ('easy-feeling', 'nervous', 'worried'),
  ('easy-feeling', 'proud', 'proud'),
  ('easy-feeling', 'bored', 'bored'),
  ('easy-feeling', 'lonely', 'lonely'),
  ('easy-feeling', 'jealous', 'jealous'),
  ('easy-feeling', 'jealous', 'envious'),
  ('easy-feeling', 'surprised', 'surprised'),
  ('easy-feeling', 'surprised', 'shocked'),
  ('easy-feeling', 'confused', 'confused'),
  ('easy-feeling', 'calm', 'calm'),
  ('easy-feeling', 'calm', 'relaxed'),
  ('easy-feeling', 'embarrassed', 'embarrassed'),
  ('easy-feeling', 'grateful', 'grateful'),
  ('easy-feeling', 'grateful', 'thankful'),
  ('easy-feeling', 'hopeful', 'hopeful'),
  ('easy-feeling', 'silly', 'silly'),
  ('easy-feeling', 'shy', 'shy'),
  ('easy-feeling', 'curious', 'curious'),
  ('easy-feeling', 'grumpy', 'grumpy'),
  ('easy-type-building', 'house', 'house'),
  ('easy-type-building', 'house', 'houses'),
  ('easy-type-building', 'school', 'school'),
  ('easy-type-building', 'school', 'schools'),
  ('easy-type-building', 'hospital', 'hospital'),
  ('easy-type-building', 'hospital', 'hospitals'),
  ('easy-type-building', 'church', 'church'),
  ('easy-type-building', 'church', 'churches'),
  ('easy-type-building', 'store', 'store'),
  ('easy-type-building', 'store', 'stores'),
  ('easy-type-building', 'store', 'shop'),
  ('easy-type-building', 'store', 'shops'),
  ('easy-type-building', 'library', 'library'),
  ('easy-type-building', 'library', 'libraries'),
  ('easy-type-building', 'castle', 'castle'),
  ('easy-type-building', 'castle', 'castles'),
  ('easy-type-building', 'museum', 'museum'),
  ('easy-type-building', 'museum', 'museums'),
  ('easy-type-building', 'bank', 'bank'),
  ('easy-type-building', 'bank', 'banks'),
  ('easy-type-building', 'hotel', 'hotel'),
  ('easy-type-building', 'hotel', 'hotels'),
  ('easy-type-building', 'barn', 'barn'),
  ('easy-type-building', 'barn', 'barns'),
  ('easy-type-building', 'factory', 'factory'),
  ('easy-type-building', 'factory', 'factories'),
  ('easy-type-building', 'garage', 'garage'),
  ('easy-type-building', 'garage', 'garages'),
  ('easy-type-building', 'apartment', 'apartment'),
  ('easy-type-building', 'apartment', 'apartments'),
  ('easy-type-building', 'mall', 'mall'),
  ('easy-type-building', 'mall', 'malls'),
  ('easy-type-building', 'temple', 'temple'),
  ('easy-type-building', 'temple', 'temples'),
  ('easy-type-building', 'stadium', 'stadium'),
  ('easy-type-building', 'stadium', 'stadiums'),
  ('easy-type-building', 'airport', 'airport'),
  ('easy-type-building', 'airport', 'airports'),
  ('easy-type-building', 'restaurant', 'restaurant'),
  ('easy-type-building', 'restaurant', 'restaurants'),
  ('easy-type-building', 'cabin', 'cabin'),
  ('easy-type-building', 'cabin', 'cabins'),
  ('easy-type-building', 'skyscraper', 'skyscraper'),
  ('easy-type-building', 'skyscraper', 'skyscrapers'),
  ('easy-type-building', 'tower', 'tower'),
  ('easy-type-building', 'tower', 'towers'),
  ('easy-type-building', 'theater', 'theater'),
  ('easy-type-building', 'theater', 'theaters'),
  ('easy-type-building', 'theater', 'theatre'),
  ('easy-type-building', 'theater', 'theatres'),
  ('easy-type-building', 'theater', 'cinema'),
  ('easy-type-building', 'office', 'office'),
  ('easy-type-building', 'office', 'offices'),
  ('easy-type-building', 'warehouse', 'warehouse'),
  ('easy-type-building', 'warehouse', 'warehouses'),
  ('easy-type-building', 'lighthouse', 'lighthouse'),
  ('easy-type-building', 'lighthouse', 'lighthouses'),
  ('easy-type-building', 'mansion', 'mansion'),
  ('easy-type-building', 'mansion', 'mansions'),
  ('easy-type-building', 'mosque', 'mosque'),
  ('easy-type-building', 'mosque', 'mosques'),
  ('easy-type-building', 'synagogue', 'synagogue'),
  ('easy-type-building', 'synagogue', 'synagogues'),
  ('easy-body-water', 'ocean', 'ocean'),
  ('easy-body-water', 'ocean', 'oceans'),
  ('easy-body-water', 'sea', 'sea'),
  ('easy-body-water', 'sea', 'seas'),
  ('easy-body-water', 'lake', 'lake'),
  ('easy-body-water', 'lake', 'lakes'),
  ('easy-body-water', 'river', 'river'),
  ('easy-body-water', 'river', 'rivers'),
  ('easy-body-water', 'pond', 'pond'),
  ('easy-body-water', 'pond', 'ponds'),
  ('easy-body-water', 'stream', 'stream'),
  ('easy-body-water', 'stream', 'streams'),
  ('easy-body-water', 'creek', 'creek'),
  ('easy-body-water', 'creek', 'creeks'),
  ('easy-body-water', 'bay', 'bay'),
  ('easy-body-water', 'bay', 'bays'),
  ('easy-body-water', 'lagoon', 'lagoon'),
  ('easy-body-water', 'lagoon', 'lagoons'),
  ('easy-body-water', 'pool', 'pool'),
  ('easy-body-water', 'pool', 'pools'),
  ('easy-body-water', 'canal', 'canal'),
  ('easy-body-water', 'canal', 'canals'),
  ('easy-body-water', 'brook', 'brook'),
  ('easy-body-water', 'brook', 'brooks'),
  ('easy-body-water', 'gulf', 'gulf'),
  ('easy-body-water', 'gulf', 'gulfs'),
  ('easy-body-water', 'harbor', 'harbor'),
  ('easy-body-water', 'harbor', 'harbors'),
  ('easy-body-water', 'harbor', 'harbour'),
  ('easy-body-water', 'harbor', 'harbours'),
  ('easy-body-water', 'reservoir', 'reservoir'),
  ('easy-body-water', 'reservoir', 'reservoirs'),
  ('easy-body-water', 'fjord', 'fjord'),
  ('easy-body-water', 'fjord', 'fjords'),
  ('easy-body-water', 'puddle', 'puddle'),
  ('easy-body-water', 'puddle', 'puddles'),
  ('easy-body-water', 'strait', 'strait'),
  ('easy-body-water', 'strait', 'straits'),
  ('easy-landform', 'mountain', 'mountain'),
  ('easy-landform', 'mountain', 'mountains'),
  ('easy-landform', 'hill', 'hill'),
  ('easy-landform', 'hill', 'hills'),
  ('easy-landform', 'valley', 'valley'),
  ('easy-landform', 'valley', 'valleys'),
  ('easy-landform', 'canyon', 'canyon'),
  ('easy-landform', 'canyon', 'canyons'),
  ('easy-landform', 'cliff', 'cliff'),
  ('easy-landform', 'cliff', 'cliffs'),
  ('easy-landform', 'cave', 'cave'),
  ('easy-landform', 'cave', 'caves'),
  ('easy-landform', 'island', 'island'),
  ('easy-landform', 'island', 'islands'),
  ('easy-landform', 'volcano', 'volcano'),
  ('easy-landform', 'volcano', 'volcanos'),
  ('easy-landform', 'volcano', 'volcanoes'),
  ('easy-landform', 'desert', 'desert'),
  ('easy-landform', 'desert', 'deserts'),
  ('easy-landform', 'plain', 'plain'),
  ('easy-landform', 'plain', 'plains'),
  ('easy-landform', 'plateau', 'plateau'),
  ('easy-landform', 'plateau', 'plateaus'),
  ('easy-landform', 'glacier', 'glacier'),
  ('easy-landform', 'glacier', 'glaciers'),
  ('easy-landform', 'peninsula', 'peninsula'),
  ('easy-landform', 'peninsula', 'peninsulas'),
  ('easy-landform', 'dune', 'dune'),
  ('easy-landform', 'dune', 'dunes'),
  ('easy-landform', 'cape', 'cape'),
  ('easy-landform', 'cape', 'capes'),
  ('easy-landform', 'reef', 'reef'),
  ('easy-landform', 'reef', 'reefs'),
  ('easy-landform', 'delta', 'delta'),
  ('easy-landform', 'delta', 'deltas'),
  ('easy-landform', 'ridge', 'ridge'),
  ('easy-landform', 'ridge', 'ridges'),
  ('easy-landform', 'beach', 'beach'),
  ('easy-landform', 'beach', 'beaches'),
  ('easy-landform', 'mesa', 'mesa'),
  ('easy-landform', 'mesa', 'mesas'),
  ('easy-landform', 'basin', 'basin'),
  ('easy-landform', 'basin', 'basins'),
  ('easy-sky', 'sun', 'sun'),
  ('easy-sky', 'moon', 'moon'),
  ('easy-sky', 'star', 'star'),
  ('easy-sky', 'star', 'stars'),
  ('easy-sky', 'cloud', 'cloud'),
  ('easy-sky', 'cloud', 'clouds'),
  ('easy-sky', 'plane', 'plane'),
  ('easy-sky', 'plane', 'planes'),
  ('easy-sky', 'plane', 'airplane'),
  ('easy-sky', 'plane', 'airplanes'),
  ('easy-sky', 'plane', 'jet'),
  ('easy-sky', 'plane', 'jets'),
  ('easy-sky', 'bird', 'bird'),
  ('easy-sky', 'bird', 'birds'),
  ('easy-sky', 'rainbow', 'rainbow'),
  ('easy-sky', 'rainbow', 'rainbows'),
  ('easy-sky', 'kite', 'kite'),
  ('easy-sky', 'kite', 'kites'),
  ('easy-sky', 'balloon', 'balloon'),
  ('easy-sky', 'balloon', 'balloons'),
  ('easy-sky', 'helicopter', 'helicopter'),
  ('easy-sky', 'helicopter', 'helicopters'),
  ('easy-sky', 'comet', 'comet'),
  ('easy-sky', 'comet', 'comets'),
  ('easy-sky', 'lightning', 'lightning'),
  ('easy-sky', 'rocket', 'rocket'),
  ('easy-sky', 'rocket', 'rockets'),
  ('easy-sky', 'meteor', 'meteor'),
  ('easy-sky', 'meteor', 'meteors'),
  ('easy-sky', 'drone', 'drone'),
  ('easy-sky', 'drone', 'drones'),
  ('easy-sky', 'fireworks', 'fireworks'),
  ('easy-sky', 'satellite', 'satellite'),
  ('easy-sky', 'satellite', 'satellites'),
  ('easy-sky', 'blimp', 'blimp'),
  ('easy-sky', 'blimp', 'blimps'),
  ('easy-fairy-tale-creature', 'dragon', 'dragon'),
  ('easy-fairy-tale-creature', 'dragon', 'dragons'),
  ('easy-fairy-tale-creature', 'unicorn', 'unicorn'),
  ('easy-fairy-tale-creature', 'unicorn', 'unicorns'),
  ('easy-fairy-tale-creature', 'fairy', 'fairy'),
  ('easy-fairy-tale-creature', 'fairy', 'fairies'),
  ('easy-fairy-tale-creature', 'elf', 'elf'),
  ('easy-fairy-tale-creature', 'elf', 'elves'),
  ('easy-fairy-tale-creature', 'giant', 'giant'),
  ('easy-fairy-tale-creature', 'giant', 'giants'),
  ('easy-fairy-tale-creature', 'goblin', 'goblin'),
  ('easy-fairy-tale-creature', 'goblin', 'goblins'),
  ('easy-fairy-tale-creature', 'mermaid', 'mermaid'),
  ('easy-fairy-tale-creature', 'mermaid', 'mermaids'),
  ('easy-fairy-tale-creature', 'troll', 'troll'),
  ('easy-fairy-tale-creature', 'troll', 'trolls'),
  ('easy-fairy-tale-creature', 'witch', 'witch'),
  ('easy-fairy-tale-creature', 'witch', 'witches'),
  ('easy-fairy-tale-creature', 'wizard', 'wizard'),
  ('easy-fairy-tale-creature', 'wizard', 'wizards'),
  ('easy-fairy-tale-creature', 'ogre', 'ogre'),
  ('easy-fairy-tale-creature', 'ogre', 'ogres'),
  ('easy-fairy-tale-creature', 'gnome', 'gnome'),
  ('easy-fairy-tale-creature', 'gnome', 'gnomes'),
  ('easy-fairy-tale-creature', 'dwarf', 'dwarf'),
  ('easy-fairy-tale-creature', 'dwarf', 'dwarves'),
  ('easy-fairy-tale-creature', 'dwarf', 'dwarfs'),
  ('easy-fairy-tale-creature', 'ghost', 'ghost'),
  ('easy-fairy-tale-creature', 'ghost', 'ghosts'),
  ('easy-fairy-tale-creature', 'vampire', 'vampire'),
  ('easy-fairy-tale-creature', 'vampire', 'vampires'),
  ('easy-fairy-tale-creature', 'werewolf', 'werewolf'),
  ('easy-fairy-tale-creature', 'werewolf', 'werewolves'),
  ('easy-fairy-tale-creature', 'pixie', 'pixie'),
  ('easy-fairy-tale-creature', 'pixie', 'pixies'),
  ('easy-fairy-tale-creature', 'centaur', 'centaur'),
  ('easy-fairy-tale-creature', 'centaur', 'centaurs'),
  ('easy-fairy-tale-creature', 'phoenix', 'phoenix'),
  ('easy-fairy-tale-creature', 'phoenix', 'phoenixes'),
  ('easy-fairy-tale-creature', 'genie', 'genie'),
  ('easy-fairy-tale-creature', 'genie', 'genies'),
  ('easy-dinosaur', 'trex', 'trex'),
  ('easy-dinosaur', 'trex', 'tyrannosaurus'),
  ('easy-dinosaur', 'trex', 'tyrannosaurusrex'),
  ('easy-dinosaur', 'trex', 'trexes'),
  ('easy-dinosaur', 'triceratops', 'triceratops'),
  ('easy-dinosaur', 'stegosaurus', 'stegosaurus'),
  ('easy-dinosaur', 'stegosaurus', 'stegosauruses'),
  ('easy-dinosaur', 'velociraptor', 'velociraptor'),
  ('easy-dinosaur', 'velociraptor', 'velociraptors'),
  ('easy-dinosaur', 'velociraptor', 'raptor'),
  ('easy-dinosaur', 'velociraptor', 'raptors'),
  ('easy-dinosaur', 'brachiosaurus', 'brachiosaurus'),
  ('easy-dinosaur', 'diplodocus', 'diplodocus'),
  ('easy-dinosaur', 'ankylosaurus', 'ankylosaurus'),
  ('easy-dinosaur', 'spinosaurus', 'spinosaurus'),
  ('easy-dinosaur', 'allosaurus', 'allosaurus'),
  ('easy-dinosaur', 'apatosaurus', 'apatosaurus'),
  ('easy-dinosaur', 'apatosaurus', 'brontosaurus'),
  ('easy-dinosaur', 'iguanodon', 'iguanodon'),
  ('easy-dinosaur', 'parasaurolophus', 'parasaurolophus'),
  ('easy-dinosaur', 'pachycephalosaurus', 'pachycephalosaurus'),
  ('easy-dinosaur', 'dilophosaurus', 'dilophosaurus'),
  ('easy-greek-letter', 'alpha', 'alpha'),
  ('easy-greek-letter', 'beta', 'beta'),
  ('easy-greek-letter', 'gamma', 'gamma'),
  ('easy-greek-letter', 'delta', 'delta'),
  ('easy-greek-letter', 'epsilon', 'epsilon'),
  ('easy-greek-letter', 'zeta', 'zeta'),
  ('easy-greek-letter', 'eta', 'eta'),
  ('easy-greek-letter', 'theta', 'theta'),
  ('easy-greek-letter', 'iota', 'iota'),
  ('easy-greek-letter', 'kappa', 'kappa'),
  ('easy-greek-letter', 'lambda', 'lambda'),
  ('easy-greek-letter', 'mu', 'mu'),
  ('easy-greek-letter', 'nu', 'nu'),
  ('easy-greek-letter', 'xi', 'xi'),
  ('easy-greek-letter', 'omicron', 'omicron'),
  ('easy-greek-letter', 'pi', 'pi'),
  ('easy-greek-letter', 'rho', 'rho'),
  ('easy-greek-letter', 'sigma', 'sigma'),
  ('easy-greek-letter', 'tau', 'tau'),
  ('easy-greek-letter', 'upsilon', 'upsilon'),
  ('easy-greek-letter', 'phi', 'phi'),
  ('easy-greek-letter', 'chi', 'chi'),
  ('easy-greek-letter', 'psi', 'psi'),
  ('easy-greek-letter', 'omega', 'omega'),
  ('easy-birthday-party', 'cake', 'cake'),
  ('easy-birthday-party', 'cake', 'cakes'),
  ('easy-birthday-party', 'candles', 'candles'),
  ('easy-birthday-party', 'candles', 'candle'),
  ('easy-birthday-party', 'balloons', 'balloons'),
  ('easy-birthday-party', 'balloons', 'balloon'),
  ('easy-birthday-party', 'presents', 'presents'),
  ('easy-birthday-party', 'presents', 'present'),
  ('easy-birthday-party', 'presents', 'gifts'),
  ('easy-birthday-party', 'presents', 'gift'),
  ('easy-birthday-party', 'music', 'music'),
  ('easy-birthday-party', 'games', 'games'),
  ('easy-birthday-party', 'games', 'game'),
  ('easy-birthday-party', 'hats', 'hats'),
  ('easy-birthday-party', 'hats', 'hat'),
  ('easy-birthday-party', 'pinata', 'pinata'),
  ('easy-birthday-party', 'pinata', 'pinatas'),
  ('easy-birthday-party', 'cards', 'cards'),
  ('easy-birthday-party', 'cards', 'card'),
  ('easy-birthday-party', 'streamers', 'streamers'),
  ('easy-birthday-party', 'streamers', 'streamer'),
  ('easy-birthday-party', 'confetti', 'confetti'),
  ('easy-birthday-party', 'clown', 'clown'),
  ('easy-birthday-party', 'clown', 'clowns'),
  ('easy-birthday-party', 'friends', 'friends'),
  ('easy-birthday-party', 'friends', 'friend'),
  ('easy-birthday-party', 'food', 'food'),
  ('easy-birthday-party', 'icecream', 'icecream'),
  ('easy-birthday-party', 'decorations', 'decorations'),
  ('easy-birthday-party', 'decorations', 'decoration'),
  ('easy-birthday-party', 'pizza', 'pizza'),
  ('easy-toy', 'doll', 'doll'),
  ('easy-toy', 'doll', 'dolls'),
  ('easy-toy', 'ball', 'ball'),
  ('easy-toy', 'ball', 'balls'),
  ('easy-toy', 'blocks', 'blocks'),
  ('easy-toy', 'blocks', 'block'),
  ('easy-toy', 'puzzle', 'puzzle'),
  ('easy-toy', 'puzzle', 'puzzles'),
  ('easy-toy', 'teddy', 'teddy'),
  ('easy-toy', 'teddy', 'teddybear'),
  ('easy-toy', 'teddy', 'teddybears'),
  ('easy-toy', 'robot', 'robot'),
  ('easy-toy', 'robot', 'robots'),
  ('easy-toy', 'kite', 'kite'),
  ('easy-toy', 'kite', 'kites'),
  ('easy-toy', 'yoyo', 'yoyo'),
  ('easy-toy', 'yoyo', 'yoyos'),
  ('easy-toy', 'truck', 'truck'),
  ('easy-toy', 'truck', 'trucks'),
  ('easy-toy', 'car', 'car'),
  ('easy-toy', 'car', 'cars'),
  ('easy-toy', 'train', 'train'),
  ('easy-toy', 'train', 'trains'),
  ('easy-toy', 'drum', 'drum'),
  ('easy-toy', 'drum', 'drums'),
  ('easy-toy', 'marbles', 'marbles'),
  ('easy-toy', 'marbles', 'marble'),
  ('easy-toy', 'bubbles', 'bubbles'),
  ('easy-toy', 'bubbles', 'bubble'),
  ('easy-toy', 'rattle', 'rattle'),
  ('easy-toy', 'rattle', 'rattles'),
  ('easy-toy', 'jumprope', 'jumprope'),
  ('easy-toy', 'jumprope', 'jumpropes'),
  ('easy-crayon-color', 'red', 'red'),
  ('easy-crayon-color', 'orange', 'orange'),
  ('easy-crayon-color', 'yellow', 'yellow'),
  ('easy-crayon-color', 'green', 'green'),
  ('easy-crayon-color', 'blue', 'blue'),
  ('easy-crayon-color', 'purple', 'purple'),
  ('easy-crayon-color', 'purple', 'violet'),
  ('easy-crayon-color', 'pink', 'pink'),
  ('easy-crayon-color', 'brown', 'brown'),
  ('easy-crayon-color', 'black', 'black'),
  ('easy-crayon-color', 'white', 'white'),
  ('easy-crayon-color', 'gray', 'gray'),
  ('easy-crayon-color', 'gray', 'grey'),
  ('easy-crayon-color', 'tan', 'tan'),
  ('easy-crayon-color', 'gold', 'gold'),
  ('easy-crayon-color', 'silver', 'silver'),
  ('easy-crayon-color', 'turquoise', 'turquoise'),
  ('easy-crayon-color', 'magenta', 'magenta'),
  ('easy-crayon-color', 'maroon', 'maroon'),
  ('easy-crayon-color', 'peach', 'peach'),
  ('medium-day-week', 'monday', 'monday'),
  ('medium-day-week', 'monday', 'mon'),
  ('medium-day-week', 'monday', 'mondays'),
  ('medium-day-week', 'tuesday', 'tuesday'),
  ('medium-day-week', 'tuesday', 'tue'),
  ('medium-day-week', 'tuesday', 'tues'),
  ('medium-day-week', 'tuesday', 'tuesdays'),
  ('medium-day-week', 'wednesday', 'wednesday'),
  ('medium-day-week', 'wednesday', 'wed'),
  ('medium-day-week', 'wednesday', 'wednesdays'),
  ('medium-day-week', 'thursday', 'thursday'),
  ('medium-day-week', 'thursday', 'thu'),
  ('medium-day-week', 'thursday', 'thur'),
  ('medium-day-week', 'thursday', 'thurs'),
  ('medium-day-week', 'thursday', 'thursdays'),
  ('medium-day-week', 'friday', 'friday'),
  ('medium-day-week', 'friday', 'fri'),
  ('medium-day-week', 'friday', 'fridays'),
  ('medium-day-week', 'saturday', 'saturday'),
  ('medium-day-week', 'saturday', 'sat'),
  ('medium-day-week', 'saturday', 'saturdays'),
  ('medium-day-week', 'sunday', 'sunday'),
  ('medium-day-week', 'sunday', 'sun'),
  ('medium-day-week', 'sunday', 'sundays'),
  ('medium-continent', 'asia', 'asia'),
  ('medium-continent', 'africa', 'africa'),
  ('medium-continent', 'europe', 'europe'),
  ('medium-continent', 'antarctica', 'antarctica'),
  ('medium-continent', 'australia', 'australia'),
  ('medium-continent', 'australia', 'oceania'),
  ('medium-continent', 'america', 'america'),
  ('medium-continent', 'america', 'americas'),
  ('medium-continent', 'america', 'northamerica'),
  ('medium-continent', 'america', 'southamerica'),
  ('medium-primary-or-secondary-color', 'red', 'red'),
  ('medium-primary-or-secondary-color', 'blue', 'blue'),
  ('medium-primary-or-secondary-color', 'yellow', 'yellow'),
  ('medium-primary-or-secondary-color', 'green', 'green'),
  ('medium-primary-or-secondary-color', 'orange', 'orange'),
  ('medium-primary-or-secondary-color', 'purple', 'purple'),
  ('medium-primary-or-secondary-color', 'purple', 'violet'),
  ('medium-color-rainbow', 'red', 'red'),
  ('medium-color-rainbow', 'orange', 'orange'),
  ('medium-color-rainbow', 'yellow', 'yellow'),
  ('medium-color-rainbow', 'green', 'green'),
  ('medium-color-rainbow', 'blue', 'blue'),
  ('medium-color-rainbow', 'indigo', 'indigo'),
  ('medium-color-rainbow', 'violet', 'violet'),
  ('medium-color-rainbow', 'violet', 'purple'),
  ('medium-time-day', 'morning', 'morning'),
  ('medium-time-day', 'afternoon', 'afternoon'),
  ('medium-time-day', 'evening', 'evening'),
  ('medium-time-day', 'night', 'night'),
  ('medium-time-day', 'night', 'nighttime'),
  ('medium-time-day', 'noon', 'noon'),
  ('medium-time-day', 'noon', 'midday'),
  ('medium-time-day', 'midnight', 'midnight'),
  ('medium-time-day', 'dawn', 'dawn'),
  ('medium-time-day', 'dawn', 'sunrise'),
  ('medium-time-day', 'dawn', 'daybreak'),
  ('medium-time-day', 'dusk', 'dusk'),
  ('medium-time-day', 'dusk', 'sunset'),
  ('medium-time-day', 'dusk', 'twilight'),
  ('medium-3d-shape', 'cube', 'cube'),
  ('medium-3d-shape', 'cube', 'cubes'),
  ('medium-3d-shape', 'sphere', 'sphere'),
  ('medium-3d-shape', 'sphere', 'spheres'),
  ('medium-3d-shape', 'cone', 'cone'),
  ('medium-3d-shape', 'cone', 'cones'),
  ('medium-3d-shape', 'cylinder', 'cylinder'),
  ('medium-3d-shape', 'cylinder', 'cylinders'),
  ('medium-3d-shape', 'pyramid', 'pyramid'),
  ('medium-3d-shape', 'pyramid', 'pyramids'),
  ('medium-3d-shape', 'prism', 'prism'),
  ('medium-3d-shape', 'prism', 'prisms'),
  ('medium-3d-shape', 'prism', 'cuboid'),
  ('medium-3d-shape', 'prism', 'cuboids'),
  ('medium-unit-time', 'second', 'second'),
  ('medium-unit-time', 'second', 'seconds'),
  ('medium-unit-time', 'minute', 'minute'),
  ('medium-unit-time', 'minute', 'minutes'),
  ('medium-unit-time', 'hour', 'hour'),
  ('medium-unit-time', 'hour', 'hours'),
  ('medium-unit-time', 'day', 'day'),
  ('medium-unit-time', 'day', 'days'),
  ('medium-unit-time', 'week', 'week'),
  ('medium-unit-time', 'week', 'weeks'),
  ('medium-unit-time', 'month', 'month'),
  ('medium-unit-time', 'month', 'months'),
  ('medium-unit-time', 'year', 'year'),
  ('medium-unit-time', 'year', 'years'),
  ('medium-unit-time', 'decade', 'decade'),
  ('medium-unit-time', 'decade', 'decades'),
  ('medium-unit-time', 'century', 'century'),
  ('medium-unit-time', 'century', 'centuries'),
  ('medium-unit-time', 'millennium', 'millennium'),
  ('medium-unit-time', 'millennium', 'millennia'),
  ('medium-chess-piece', 'king', 'king'),
  ('medium-chess-piece', 'king', 'kings'),
  ('medium-chess-piece', 'queen', 'queen'),
  ('medium-chess-piece', 'queen', 'queens'),
  ('medium-chess-piece', 'rook', 'rook'),
  ('medium-chess-piece', 'rook', 'rooks'),
  ('medium-chess-piece', 'rook', 'castle'),
  ('medium-chess-piece', 'rook', 'castles'),
  ('medium-chess-piece', 'bishop', 'bishop'),
  ('medium-chess-piece', 'bishop', 'bishops'),
  ('medium-chess-piece', 'knight', 'knight'),
  ('medium-chess-piece', 'knight', 'knights'),
  ('medium-chess-piece', 'pawn', 'pawn'),
  ('medium-chess-piece', 'pawn', 'pawns'),
  ('medium-compass-direction', 'north', 'north'),
  ('medium-compass-direction', 'north', 'n'),
  ('medium-compass-direction', 'south', 'south'),
  ('medium-compass-direction', 'south', 's'),
  ('medium-compass-direction', 'east', 'east'),
  ('medium-compass-direction', 'east', 'e'),
  ('medium-compass-direction', 'west', 'west'),
  ('medium-compass-direction', 'west', 'w'),
  ('medium-compass-direction', 'northeast', 'northeast'),
  ('medium-compass-direction', 'northeast', 'ne'),
  ('medium-compass-direction', 'northwest', 'northwest'),
  ('medium-compass-direction', 'northwest', 'nw'),
  ('medium-compass-direction', 'southeast', 'southeast'),
  ('medium-compass-direction', 'southeast', 'se'),
  ('medium-compass-direction', 'southwest', 'southwest'),
  ('medium-compass-direction', 'southwest', 'sw'),
  ('medium-number-standard-die', 'one', 'one'),
  ('medium-number-standard-die', 'one', '1'),
  ('medium-number-standard-die', 'two', 'two'),
  ('medium-number-standard-die', 'two', '2'),
  ('medium-number-standard-die', 'three', 'three'),
  ('medium-number-standard-die', 'three', '3'),
  ('medium-number-standard-die', 'four', 'four'),
  ('medium-number-standard-die', 'four', '4'),
  ('medium-number-standard-die', 'five', 'five'),
  ('medium-number-standard-die', 'five', '5'),
  ('medium-number-standard-die', 'six', 'six'),
  ('medium-number-standard-die', 'six', '6'),
  ('medium-basic-emotion', 'joy', 'joy'),
  ('medium-basic-emotion', 'joy', 'happy'),
  ('medium-basic-emotion', 'joy', 'happiness'),
  ('medium-basic-emotion', 'sadness', 'sadness'),
  ('medium-basic-emotion', 'sadness', 'sad'),
  ('medium-basic-emotion', 'anger', 'anger'),
  ('medium-basic-emotion', 'anger', 'angry'),
  ('medium-basic-emotion', 'anger', 'mad'),
  ('medium-basic-emotion', 'fear', 'fear'),
  ('medium-basic-emotion', 'fear', 'scared'),
  ('medium-basic-emotion', 'fear', 'afraid'),
  ('medium-basic-emotion', 'disgust', 'disgust'),
  ('medium-basic-emotion', 'disgust', 'disgusted'),
  ('medium-basic-emotion', 'surprise', 'surprise'),
  ('medium-basic-emotion', 'surprise', 'surprised'),
  ('medium-basic-emotion', 'surprise', 'shocked'),
  ('medium-part-plant', 'root', 'root'),
  ('medium-part-plant', 'root', 'roots'),
  ('medium-part-plant', 'stem', 'stem'),
  ('medium-part-plant', 'stem', 'stems'),
  ('medium-part-plant', 'leaf', 'leaf'),
  ('medium-part-plant', 'leaf', 'leaves'),
  ('medium-part-plant', 'flower', 'flower'),
  ('medium-part-plant', 'flower', 'flowers'),
  ('medium-part-plant', 'seed', 'seed'),
  ('medium-part-plant', 'seed', 'seeds'),
  ('medium-part-plant', 'petal', 'petal'),
  ('medium-part-plant', 'petal', 'petals'),
  ('medium-part-plant', 'bud', 'bud'),
  ('medium-part-plant', 'bud', 'buds'),
  ('medium-part-tree', 'trunk', 'trunk'),
  ('medium-part-tree', 'trunk', 'trunks'),
  ('medium-part-tree', 'branch', 'branch'),
  ('medium-part-tree', 'branch', 'branches'),
  ('medium-part-tree', 'branch', 'limb'),
  ('medium-part-tree', 'branch', 'limbs'),
  ('medium-part-tree', 'leaf', 'leaf'),
  ('medium-part-tree', 'leaf', 'leaves'),
  ('medium-part-tree', 'root', 'root'),
  ('medium-part-tree', 'root', 'roots'),
  ('medium-part-tree', 'bark', 'bark'),
  ('medium-part-tree', 'twig', 'twig'),
  ('medium-part-tree', 'twig', 'twigs'),
  ('medium-part-tree', 'canopy', 'canopy'),
  ('medium-part-tree', 'canopy', 'canopies'),
  ('medium-type-shoe', 'sneakers', 'sneakers'),
  ('medium-type-shoe', 'sneakers', 'sneaker'),
  ('medium-type-shoe', 'boots', 'boots'),
  ('medium-type-shoe', 'boots', 'boot'),
  ('medium-type-shoe', 'sandals', 'sandals'),
  ('medium-type-shoe', 'sandals', 'sandal'),
  ('medium-type-shoe', 'slippers', 'slippers'),
  ('medium-type-shoe', 'slippers', 'slipper'),
  ('medium-type-shoe', 'heels', 'heels'),
  ('medium-type-shoe', 'heels', 'heel'),
  ('medium-type-shoe', 'loafers', 'loafers'),
  ('medium-type-shoe', 'loafers', 'loafer'),
  ('medium-type-shoe', 'flipflops', 'flipflops'),
  ('medium-type-shoe', 'flipflops', 'flipflop'),
  ('medium-type-shoe', 'cleats', 'cleats'),
  ('medium-type-shoe', 'cleats', 'cleat'),
  ('medium-type-shoe', 'clogs', 'clogs'),
  ('medium-type-shoe', 'clogs', 'clog'),
  ('medium-type-shoe', 'flats', 'flats'),
  ('medium-type-shoe', 'flats', 'flat'),
  ('medium-way-cook-eggs', 'scrambled', 'scrambled'),
  ('medium-way-cook-eggs', 'fried', 'fried'),
  ('medium-way-cook-eggs', 'fried', 'sunnyside'),
  ('medium-way-cook-eggs', 'boiled', 'boiled'),
  ('medium-way-cook-eggs', 'boiled', 'hardboiled'),
  ('medium-way-cook-eggs', 'boiled', 'softboiled'),
  ('medium-way-cook-eggs', 'poached', 'poached'),
  ('medium-way-cook-eggs', 'omelet', 'omelet'),
  ('medium-way-cook-eggs', 'omelet', 'omelette'),
  ('medium-way-cook-eggs', 'deviled', 'deviled'),
  ('medium-way-cook-food', 'bake', 'bake'),
  ('medium-way-cook-food', 'bake', 'baking'),
  ('medium-way-cook-food', 'bake', 'baked'),
  ('medium-way-cook-food', 'boil', 'boil'),
  ('medium-way-cook-food', 'boil', 'boiling'),
  ('medium-way-cook-food', 'boil', 'boiled'),
  ('medium-way-cook-food', 'fry', 'fry'),
  ('medium-way-cook-food', 'fry', 'frying'),
  ('medium-way-cook-food', 'fry', 'fried'),
  ('medium-way-cook-food', 'grill', 'grill'),
  ('medium-way-cook-food', 'grill', 'grilling'),
  ('medium-way-cook-food', 'grill', 'grilled'),
  ('medium-way-cook-food', 'grill', 'barbecue'),
  ('medium-way-cook-food', 'grill', 'bbq'),
  ('medium-way-cook-food', 'roast', 'roast'),
  ('medium-way-cook-food', 'roast', 'roasting'),
  ('medium-way-cook-food', 'roast', 'roasted'),
  ('medium-way-cook-food', 'steam', 'steam'),
  ('medium-way-cook-food', 'steam', 'steaming'),
  ('medium-way-cook-food', 'steam', 'steamed'),
  ('medium-way-cook-food', 'simmer', 'simmer'),
  ('medium-way-cook-food', 'saute', 'saute'),
  ('medium-way-cook-food', 'saute', 'sauteing'),
  ('medium-way-cook-food', 'saute', 'sauteed'),
  ('medium-way-cook-food', 'broil', 'broil'),
  ('medium-way-cook-food', 'toast', 'toast'),
  ('medium-way-cook-food', 'toast', 'toasting'),
  ('medium-way-cook-food', 'toast', 'toasted'),
  ('medium-way-cook-food', 'microwave', 'microwave'),
  ('medium-way-cook-food', 'microwave', 'microwaving'),
  ('medium-way-cook-food', 'microwave', 'microwaved'),
  ('medium-kitchen-appliance', 'oven', 'oven'),
  ('medium-kitchen-appliance', 'oven', 'ovens'),
  ('medium-kitchen-appliance', 'stove', 'stove'),
  ('medium-kitchen-appliance', 'stove', 'stoves'),
  ('medium-kitchen-appliance', 'stove', 'range'),
  ('medium-kitchen-appliance', 'fridge', 'fridge'),
  ('medium-kitchen-appliance', 'fridge', 'fridges'),
  ('medium-kitchen-appliance', 'fridge', 'refrigerator'),
  ('medium-kitchen-appliance', 'fridge', 'refrigerators'),
  ('medium-kitchen-appliance', 'microwave', 'microwave'),
  ('medium-kitchen-appliance', 'microwave', 'microwaves'),
  ('medium-kitchen-appliance', 'toaster', 'toaster'),
  ('medium-kitchen-appliance', 'toaster', 'toasters'),
  ('medium-kitchen-appliance', 'blender', 'blender'),
  ('medium-kitchen-appliance', 'blender', 'blenders'),
  ('medium-kitchen-appliance', 'dishwasher', 'dishwasher'),
  ('medium-kitchen-appliance', 'dishwasher', 'dishwashers'),
  ('medium-kitchen-appliance', 'mixer', 'mixer'),
  ('medium-kitchen-appliance', 'mixer', 'mixers'),
  ('medium-kitchen-appliance', 'freezer', 'freezer'),
  ('medium-kitchen-appliance', 'freezer', 'freezers'),
  ('medium-kitchen-appliance', 'kettle', 'kettle'),
  ('medium-kitchen-appliance', 'kettle', 'kettles'),
  ('medium-kitchen-appliance', 'coffeemaker', 'coffeemaker'),
  ('medium-kitchen-appliance', 'coffeemaker', 'coffeemakers'),
  ('medium-hot-drink', 'coffee', 'coffee'),
  ('medium-hot-drink', 'tea', 'tea'),
  ('medium-hot-drink', 'cocoa', 'cocoa'),
  ('medium-hot-drink', 'cocoa', 'hotchocolate'),
  ('medium-hot-drink', 'cocoa', 'hotcocoa'),
  ('medium-hot-drink', 'cider', 'cider'),
  ('medium-hot-drink', 'latte', 'latte'),
  ('medium-hot-drink', 'cappuccino', 'cappuccino'),
  ('medium-hot-drink', 'espresso', 'espresso'),
  ('medium-hot-drink', 'chai', 'chai'),
  ('medium-hot-drink', 'mocha', 'mocha'),
  ('medium-citrus-fruit', 'orange', 'orange'),
  ('medium-citrus-fruit', 'orange', 'oranges'),
  ('medium-citrus-fruit', 'lemon', 'lemon'),
  ('medium-citrus-fruit', 'lemon', 'lemons'),
  ('medium-citrus-fruit', 'lime', 'lime'),
  ('medium-citrus-fruit', 'lime', 'limes'),
  ('medium-citrus-fruit', 'grapefruit', 'grapefruit'),
  ('medium-citrus-fruit', 'grapefruit', 'grapefruits'),
  ('medium-citrus-fruit', 'tangerine', 'tangerine'),
  ('medium-citrus-fruit', 'tangerine', 'tangerines'),
  ('medium-citrus-fruit', 'clementine', 'clementine'),
  ('medium-citrus-fruit', 'clementine', 'clementines'),
  ('medium-citrus-fruit', 'pomelo', 'pomelo'),
  ('medium-citrus-fruit', 'pomelo', 'pomelos'),
  ('medium-citrus-fruit', 'kumquat', 'kumquat'),
  ('medium-citrus-fruit', 'kumquat', 'kumquats'),
  ('medium-citrus-fruit', 'mandarin', 'mandarin'),
  ('medium-citrus-fruit', 'mandarin', 'mandarins'),
  ('medium-berry', 'strawberry', 'strawberry'),
  ('medium-berry', 'strawberry', 'strawberries'),
  ('medium-berry', 'blueberry', 'blueberry'),
  ('medium-berry', 'blueberry', 'blueberries'),
  ('medium-berry', 'raspberry', 'raspberry'),
  ('medium-berry', 'raspberry', 'raspberries'),
  ('medium-berry', 'blackberry', 'blackberry'),
  ('medium-berry', 'blackberry', 'blackberries'),
  ('medium-berry', 'cranberry', 'cranberry'),
  ('medium-berry', 'cranberry', 'cranberries'),
  ('medium-berry', 'gooseberry', 'gooseberry'),
  ('medium-berry', 'gooseberry', 'gooseberries'),
  ('medium-berry', 'elderberry', 'elderberry'),
  ('medium-berry', 'elderberry', 'elderberries'),
  ('medium-berry', 'boysenberry', 'boysenberry'),
  ('medium-berry', 'boysenberry', 'boysenberries'),
  ('medium-berry', 'mulberry', 'mulberry'),
  ('medium-berry', 'mulberry', 'mulberries'),
  ('medium-berry', 'huckleberry', 'huckleberry'),
  ('medium-berry', 'huckleberry', 'huckleberries'),
  ('medium-berry', 'lingonberry', 'lingonberry'),
  ('medium-berry', 'lingonberry', 'lingonberries'),
  ('medium-natural-disaster', 'earthquake', 'earthquake'),
  ('medium-natural-disaster', 'earthquake', 'earthquakes'),
  ('medium-natural-disaster', 'tornado', 'tornado'),
  ('medium-natural-disaster', 'tornado', 'tornados'),
  ('medium-natural-disaster', 'tornado', 'tornadoes'),
  ('medium-natural-disaster', 'hurricane', 'hurricane'),
  ('medium-natural-disaster', 'hurricane', 'hurricanes'),
  ('medium-natural-disaster', 'flood', 'flood'),
  ('medium-natural-disaster', 'flood', 'floods'),
  ('medium-natural-disaster', 'wildfire', 'wildfire'),
  ('medium-natural-disaster', 'wildfire', 'wildfires'),
  ('medium-natural-disaster', 'tsunami', 'tsunami'),
  ('medium-natural-disaster', 'tsunami', 'tsunamis'),
  ('medium-natural-disaster', 'volcano', 'volcano'),
  ('medium-natural-disaster', 'volcano', 'volcanoes'),
  ('medium-natural-disaster', 'volcano', 'eruption'),
  ('medium-natural-disaster', 'volcano', 'eruptions'),
  ('medium-natural-disaster', 'avalanche', 'avalanche'),
  ('medium-natural-disaster', 'avalanche', 'avalanches'),
  ('medium-natural-disaster', 'drought', 'drought'),
  ('medium-natural-disaster', 'drought', 'droughts'),
  ('medium-natural-disaster', 'blizzard', 'blizzard'),
  ('medium-natural-disaster', 'blizzard', 'blizzards'),
  ('medium-natural-disaster', 'landslide', 'landslide'),
  ('medium-natural-disaster', 'landslide', 'landslides'),
  ('medium-building-farm', 'barn', 'barn'),
  ('medium-building-farm', 'barn', 'barns'),
  ('medium-building-farm', 'silo', 'silo'),
  ('medium-building-farm', 'silo', 'silos'),
  ('medium-building-farm', 'coop', 'coop'),
  ('medium-building-farm', 'coop', 'coops'),
  ('medium-building-farm', 'coop', 'henhouse'),
  ('medium-building-farm', 'coop', 'henhouses'),
  ('medium-building-farm', 'stable', 'stable'),
  ('medium-building-farm', 'stable', 'stables'),
  ('medium-building-farm', 'shed', 'shed'),
  ('medium-building-farm', 'shed', 'sheds'),
  ('medium-building-farm', 'farmhouse', 'farmhouse'),
  ('medium-building-farm', 'farmhouse', 'farmhouses'),
  ('medium-building-farm', 'greenhouse', 'greenhouse'),
  ('medium-building-farm', 'greenhouse', 'greenhouses'),
  ('medium-part-book', 'cover', 'cover'),
  ('medium-part-book', 'cover', 'covers'),
  ('medium-part-book', 'page', 'page'),
  ('medium-part-book', 'page', 'pages'),
  ('medium-part-book', 'spine', 'spine'),
  ('medium-part-book', 'spine', 'spines'),
  ('medium-part-book', 'spine', 'binding'),
  ('medium-part-book', 'chapter', 'chapter'),
  ('medium-part-book', 'chapter', 'chapters'),
  ('medium-part-book', 'title', 'title'),
  ('medium-part-book', 'title', 'titles'),
  ('medium-part-book', 'index', 'index'),
  ('medium-part-book', 'index', 'indexes'),
  ('medium-part-book', 'glossary', 'glossary'),
  ('medium-part-book', 'glossary', 'glossaries'),
  ('medium-part-book', 'contents', 'contents'),
  ('medium-pet-bird', 'parrot', 'parrot'),
  ('medium-pet-bird', 'parrot', 'parrots'),
  ('medium-pet-bird', 'parakeet', 'parakeet'),
  ('medium-pet-bird', 'parakeet', 'parakeets'),
  ('medium-pet-bird', 'parakeet', 'budgie'),
  ('medium-pet-bird', 'parakeet', 'budgies'),
  ('medium-pet-bird', 'parakeet', 'budgerigar'),
  ('medium-pet-bird', 'parakeet', 'budgerigars'),
  ('medium-pet-bird', 'canary', 'canary'),
  ('medium-pet-bird', 'canary', 'canaries'),
  ('medium-pet-bird', 'cockatiel', 'cockatiel'),
  ('medium-pet-bird', 'cockatiel', 'cockatiels'),
  ('medium-pet-bird', 'finch', 'finch'),
  ('medium-pet-bird', 'finch', 'finches'),
  ('medium-pet-bird', 'lovebird', 'lovebird'),
  ('medium-pet-bird', 'lovebird', 'lovebirds'),
  ('medium-big-cat', 'lion', 'lion'),
  ('medium-big-cat', 'lion', 'lions'),
  ('medium-big-cat', 'tiger', 'tiger'),
  ('medium-big-cat', 'tiger', 'tigers'),
  ('medium-big-cat', 'leopard', 'leopard'),
  ('medium-big-cat', 'leopard', 'leopards'),
  ('medium-big-cat', 'leopard', 'snowleopard'),
  ('medium-big-cat', 'cheetah', 'cheetah'),
  ('medium-big-cat', 'cheetah', 'cheetahs'),
  ('medium-big-cat', 'jaguar', 'jaguar'),
  ('medium-big-cat', 'jaguar', 'jaguars'),
  ('medium-big-cat', 'cougar', 'cougar'),
  ('medium-big-cat', 'cougar', 'cougars'),
  ('medium-big-cat', 'cougar', 'puma'),
  ('medium-big-cat', 'cougar', 'pumas'),
  ('medium-big-cat', 'cougar', 'mountainlion'),
  ('medium-big-cat', 'panther', 'panther'),
  ('medium-big-cat', 'panther', 'panthers'),
  ('medium-big-cat', 'lynx', 'lynx'),
  ('medium-big-cat', 'lynx', 'lynxes'),
  ('medium-rodent', 'mouse', 'mouse'),
  ('medium-rodent', 'mouse', 'mice'),
  ('medium-rodent', 'rat', 'rat'),
  ('medium-rodent', 'rat', 'rats'),
  ('medium-rodent', 'squirrel', 'squirrel'),
  ('medium-rodent', 'squirrel', 'squirrels'),
  ('medium-rodent', 'hamster', 'hamster'),
  ('medium-rodent', 'hamster', 'hamsters'),
  ('medium-rodent', 'gerbil', 'gerbil'),
  ('medium-rodent', 'gerbil', 'gerbils'),
  ('medium-rodent', 'chipmunk', 'chipmunk'),
  ('medium-rodent', 'chipmunk', 'chipmunks'),
  ('medium-rodent', 'beaver', 'beaver'),
  ('medium-rodent', 'beaver', 'beavers'),
  ('medium-rodent', 'porcupine', 'porcupine'),
  ('medium-rodent', 'porcupine', 'porcupines'),
  ('medium-rodent', 'capybara', 'capybara'),
  ('medium-rodent', 'capybara', 'capybaras'),
  ('medium-rodent', 'guineapig', 'guineapig'),
  ('medium-rodent', 'guineapig', 'guineapigs'),
  ('medium-primate', 'monkey', 'monkey'),
  ('medium-primate', 'monkey', 'monkeys'),
  ('medium-primate', 'gorilla', 'gorilla'),
  ('medium-primate', 'gorilla', 'gorillas'),
  ('medium-primate', 'chimpanzee', 'chimpanzee'),
  ('medium-primate', 'chimpanzee', 'chimpanzees'),
  ('medium-primate', 'chimpanzee', 'chimp'),
  ('medium-primate', 'chimpanzee', 'chimps'),
  ('medium-primate', 'orangutan', 'orangutan'),
  ('medium-primate', 'orangutan', 'orangutans'),
  ('medium-primate', 'baboon', 'baboon'),
  ('medium-primate', 'baboon', 'baboons'),
  ('medium-primate', 'lemur', 'lemur'),
  ('medium-primate', 'lemur', 'lemurs'),
  ('medium-primate', 'gibbon', 'gibbon'),
  ('medium-primate', 'gibbon', 'gibbons'),
  ('medium-primate', 'bonobo', 'bonobo'),
  ('medium-primate', 'bonobo', 'bonobos'),
  ('medium-primate', 'ape', 'ape'),
  ('medium-primate', 'ape', 'apes'),
  ('medium-amphibian', 'frog', 'frog'),
  ('medium-amphibian', 'frog', 'frogs'),
  ('medium-amphibian', 'toad', 'toad'),
  ('medium-amphibian', 'toad', 'toads'),
  ('medium-amphibian', 'salamander', 'salamander'),
  ('medium-amphibian', 'salamander', 'salamanders'),
  ('medium-amphibian', 'newt', 'newt'),
  ('medium-amphibian', 'newt', 'newts'),
  ('medium-amphibian', 'axolotl', 'axolotl'),
  ('medium-amphibian', 'axolotl', 'axolotls'),
  ('medium-amphibian', 'caecilian', 'caecilian'),
  ('medium-amphibian', 'caecilian', 'caecilians'),
  ('medium-marsupial', 'kangaroo', 'kangaroo'),
  ('medium-marsupial', 'kangaroo', 'kangaroos'),
  ('medium-marsupial', 'koala', 'koala'),
  ('medium-marsupial', 'koala', 'koalas'),
  ('medium-marsupial', 'wombat', 'wombat'),
  ('medium-marsupial', 'wombat', 'wombats'),
  ('medium-marsupial', 'opossum', 'opossum'),
  ('medium-marsupial', 'opossum', 'opossums'),
  ('medium-marsupial', 'opossum', 'possum'),
  ('medium-marsupial', 'opossum', 'possums'),
  ('medium-marsupial', 'wallaby', 'wallaby'),
  ('medium-marsupial', 'wallaby', 'wallabies'),
  ('medium-marsupial', 'bandicoot', 'bandicoot'),
  ('medium-marsupial', 'bandicoot', 'bandicoots'),
  ('medium-marsupial', 'quokka', 'quokka'),
  ('medium-marsupial', 'quokka', 'quokkas'),
  ('medium-marsupial', 'tasmaniandevil', 'tasmaniandevil'),
  ('medium-marsupial', 'tasmaniandevil', 'tasmaniandevils'),
  ('medium-marsupial', 'tasmaniandevil', 'devil'),
  ('medium-marsupial', 'tasmaniandevil', 'devils'),
  ('medium-marsupial', 'sugarglider', 'sugarglider'),
  ('medium-marsupial', 'sugarglider', 'sugargliders'),
  ('medium-farm-crop', 'corn', 'corn'),
  ('medium-farm-crop', 'wheat', 'wheat'),
  ('medium-farm-crop', 'rice', 'rice'),
  ('medium-farm-crop', 'soybeans', 'soybeans'),
  ('medium-farm-crop', 'soybeans', 'soybean'),
  ('medium-farm-crop', 'soybeans', 'soy'),
  ('medium-farm-crop', 'cotton', 'cotton'),
  ('medium-farm-crop', 'oats', 'oats'),
  ('medium-farm-crop', 'oats', 'oat'),
  ('medium-farm-crop', 'barley', 'barley'),
  ('medium-farm-crop', 'hay', 'hay'),
  ('medium-farm-crop', 'rye', 'rye'),
  ('medium-farm-crop', 'sugarcane', 'sugarcane'),
  ('medium-farm-crop', 'potatoes', 'potatoes'),
  ('medium-farm-crop', 'potatoes', 'potato'),
  ('medium-roman-numeral-letter', 'i', 'i'),
  ('medium-roman-numeral-letter', 'v', 'v'),
  ('medium-roman-numeral-letter', 'x', 'x'),
  ('medium-roman-numeral-letter', 'l', 'l'),
  ('medium-roman-numeral-letter', 'c', 'c'),
  ('medium-roman-numeral-letter', 'd', 'd'),
  ('medium-roman-numeral-letter', 'm', 'm'),
  ('medium-musical-note-letter', 'a', 'a'),
  ('medium-musical-note-letter', 'b', 'b'),
  ('medium-musical-note-letter', 'c', 'c'),
  ('medium-musical-note-letter', 'd', 'd'),
  ('medium-musical-note-letter', 'e', 'e'),
  ('medium-musical-note-letter', 'f', 'f'),
  ('medium-musical-note-letter', 'g', 'g'),
  ('medium-part-speech', 'noun', 'noun'),
  ('medium-part-speech', 'noun', 'nouns'),
  ('medium-part-speech', 'verb', 'verb'),
  ('medium-part-speech', 'verb', 'verbs'),
  ('medium-part-speech', 'adjective', 'adjective'),
  ('medium-part-speech', 'adjective', 'adjectives'),
  ('medium-part-speech', 'adverb', 'adverb'),
  ('medium-part-speech', 'adverb', 'adverbs'),
  ('medium-part-speech', 'pronoun', 'pronoun'),
  ('medium-part-speech', 'pronoun', 'pronouns'),
  ('medium-part-speech', 'preposition', 'preposition'),
  ('medium-part-speech', 'preposition', 'prepositions'),
  ('medium-part-speech', 'conjunction', 'conjunction'),
  ('medium-part-speech', 'conjunction', 'conjunctions'),
  ('medium-part-speech', 'interjection', 'interjection'),
  ('medium-part-speech', 'interjection', 'interjections'),
  ('medium-part-speech', 'determiner', 'determiner'),
  ('medium-part-speech', 'determiner', 'determiners'),
  ('medium-winter-sport', 'skiing', 'skiing'),
  ('medium-winter-sport', 'skiing', 'ski'),
  ('medium-winter-sport', 'snowboarding', 'snowboarding'),
  ('medium-winter-sport', 'skating', 'skating'),
  ('medium-winter-sport', 'skating', 'iceskating'),
  ('medium-winter-sport', 'skating', 'figureskating'),
  ('medium-winter-sport', 'hockey', 'hockey'),
  ('medium-winter-sport', 'curling', 'curling'),
  ('medium-winter-sport', 'sledding', 'sledding'),
  ('medium-winter-sport', 'sledding', 'sled'),
  ('medium-winter-sport', 'bobsled', 'bobsled'),
  ('medium-winter-sport', 'bobsled', 'bobsleigh'),
  ('medium-winter-sport', 'luge', 'luge'),
  ('medium-winter-sport', 'biathlon', 'biathlon'),
  ('medium-water-sport', 'swimming', 'swimming'),
  ('medium-water-sport', 'swimming', 'swim'),
  ('medium-water-sport', 'surfing', 'surfing'),
  ('medium-water-sport', 'surfing', 'surf'),
  ('medium-water-sport', 'diving', 'diving'),
  ('medium-water-sport', 'diving', 'dive'),
  ('medium-water-sport', 'sailing', 'sailing'),
  ('medium-water-sport', 'sailing', 'sail'),
  ('medium-water-sport', 'kayaking', 'kayaking'),
  ('medium-water-sport', 'kayaking', 'kayak'),
  ('medium-water-sport', 'kayaking', 'canoeing'),
  ('medium-water-sport', 'kayaking', 'canoe'),
  ('medium-water-sport', 'rowing', 'rowing'),
  ('medium-water-sport', 'waterskiing', 'waterskiing'),
  ('medium-water-sport', 'snorkeling', 'snorkeling'),
  ('medium-water-sport', 'snorkeling', 'snorkelling'),
  ('medium-water-sport', 'paddleboarding', 'paddleboarding'),
  ('medium-water-sport', 'waterpolo', 'waterpolo'),
  ('medium-martial-art', 'karate', 'karate'),
  ('medium-martial-art', 'judo', 'judo'),
  ('medium-martial-art', 'taekwondo', 'taekwondo'),
  ('medium-martial-art', 'kungfu', 'kungfu'),
  ('medium-martial-art', 'aikido', 'aikido'),
  ('medium-martial-art', 'jujitsu', 'jujitsu'),
  ('medium-martial-art', 'jujitsu', 'jiujitsu'),
  ('medium-martial-art', 'capoeira', 'capoeira'),
  ('medium-martial-art', 'kickboxing', 'kickboxing'),
  ('medium-martial-art', 'muaythai', 'muaythai'),
  ('medium-four-sided-shape', 'square', 'square'),
  ('medium-four-sided-shape', 'square', 'squares'),
  ('medium-four-sided-shape', 'rectangle', 'rectangle'),
  ('medium-four-sided-shape', 'rectangle', 'rectangles'),
  ('medium-four-sided-shape', 'rhombus', 'rhombus'),
  ('medium-four-sided-shape', 'rhombus', 'diamond'),
  ('medium-four-sided-shape', 'rhombus', 'diamonds'),
  ('medium-four-sided-shape', 'rhombus', 'rhombuses'),
  ('medium-four-sided-shape', 'trapezoid', 'trapezoid'),
  ('medium-four-sided-shape', 'trapezoid', 'trapezoids'),
  ('medium-four-sided-shape', 'trapezoid', 'trapezium'),
  ('medium-four-sided-shape', 'trapezoid', 'trapeziums'),
  ('medium-four-sided-shape', 'parallelogram', 'parallelogram'),
  ('medium-four-sided-shape', 'parallelogram', 'parallelograms'),
  ('medium-four-sided-shape', 'kite', 'kite'),
  ('medium-four-sided-shape', 'kite', 'kites'),
  ('medium-four-sided-shape', 'quadrilateral', 'quadrilateral'),
  ('medium-four-sided-shape', 'quadrilateral', 'quadrilaterals'),
  ('medium-sandwich-meat', 'ham', 'ham'),
  ('medium-sandwich-meat', 'turkey', 'turkey'),
  ('medium-sandwich-meat', 'bologna', 'bologna'),
  ('medium-sandwich-meat', 'bologna', 'baloney'),
  ('medium-sandwich-meat', 'salami', 'salami'),
  ('medium-sandwich-meat', 'pastrami', 'pastrami'),
  ('medium-sandwich-meat', 'chicken', 'chicken'),
  ('medium-sandwich-meat', 'beef', 'beef'),
  ('medium-sandwich-meat', 'beef', 'roastbeef'),
  ('medium-sandwich-meat', 'beef', 'cornedbeef'),
  ('medium-sandwich-meat', 'bacon', 'bacon'),
  ('medium-santas-reindeer', 'dasher', 'dasher'),
  ('medium-santas-reindeer', 'dancer', 'dancer'),
  ('medium-santas-reindeer', 'prancer', 'prancer'),
  ('medium-santas-reindeer', 'vixen', 'vixen'),
  ('medium-santas-reindeer', 'comet', 'comet'),
  ('medium-santas-reindeer', 'cupid', 'cupid'),
  ('medium-santas-reindeer', 'donner', 'donner'),
  ('medium-santas-reindeer', 'donner', 'donder'),
  ('medium-santas-reindeer', 'blitzen', 'blitzen'),
  ('medium-santas-reindeer', 'rudolph', 'rudolph'),
  ('medium-month-31-days', 'january', 'january'),
  ('medium-month-31-days', 'january', 'jan'),
  ('medium-month-31-days', 'march', 'march'),
  ('medium-month-31-days', 'march', 'mar'),
  ('medium-month-31-days', 'may', 'may'),
  ('medium-month-31-days', 'july', 'july'),
  ('medium-month-31-days', 'july', 'jul'),
  ('medium-month-31-days', 'august', 'august'),
  ('medium-month-31-days', 'august', 'aug'),
  ('medium-month-31-days', 'october', 'october'),
  ('medium-month-31-days', 'october', 'oct'),
  ('medium-month-31-days', 'december', 'december'),
  ('medium-month-31-days', 'december', 'dec'),
  ('hard-season', 'spring', 'spring'),
  ('hard-season', 'summer', 'summer'),
  ('hard-season', 'autumn', 'autumn'),
  ('hard-season', 'autumn', 'fall'),
  ('hard-season', 'winter', 'winter'),
  ('hard-card-suit', 'hearts', 'hearts'),
  ('hard-card-suit', 'hearts', 'heart'),
  ('hard-card-suit', 'diamonds', 'diamonds'),
  ('hard-card-suit', 'diamonds', 'diamond'),
  ('hard-card-suit', 'clubs', 'clubs'),
  ('hard-card-suit', 'clubs', 'club'),
  ('hard-card-suit', 'spades', 'spades'),
  ('hard-card-suit', 'spades', 'spade'),
  ('hard-ocean', 'atlantic', 'atlantic'),
  ('hard-ocean', 'pacific', 'pacific'),
  ('hard-ocean', 'indian', 'indian'),
  ('hard-ocean', 'arctic', 'arctic'),
  ('hard-ocean', 'southern', 'southern'),
  ('hard-color-traffic-light', 'red', 'red'),
  ('hard-color-traffic-light', 'yellow', 'yellow'),
  ('hard-color-traffic-light', 'yellow', 'amber'),
  ('hard-color-traffic-light', 'green', 'green'),
  ('hard-basic-taste', 'sweet', 'sweet'),
  ('hard-basic-taste', 'sour', 'sour'),
  ('hard-basic-taste', 'salty', 'salty'),
  ('hard-basic-taste', 'salty', 'salt'),
  ('hard-basic-taste', 'bitter', 'bitter'),
  ('hard-basic-taste', 'umami', 'umami'),
  ('hard-five-senses', 'sight', 'sight'),
  ('hard-five-senses', 'sight', 'see'),
  ('hard-five-senses', 'sight', 'vision'),
  ('hard-five-senses', 'hearing', 'hearing'),
  ('hard-five-senses', 'hearing', 'hear'),
  ('hard-five-senses', 'smell', 'smell'),
  ('hard-five-senses', 'taste', 'taste'),
  ('hard-five-senses', 'touch', 'touch'),
  ('hard-state-matter', 'solid', 'solid'),
  ('hard-state-matter', 'solid', 'solids'),
  ('hard-state-matter', 'liquid', 'liquid'),
  ('hard-state-matter', 'liquid', 'liquids'),
  ('hard-state-matter', 'gas', 'gas'),
  ('hard-state-matter', 'gas', 'gases'),
  ('hard-state-matter', 'plasma', 'plasma'),
  ('hard-type-triangle-sides', 'equilateral', 'equilateral'),
  ('hard-type-triangle-sides', 'isosceles', 'isosceles'),
  ('hard-type-triangle-sides', 'scalene', 'scalene'),
  ('hard-cardinal-direction', 'north', 'north'),
  ('hard-cardinal-direction', 'south', 'south'),
  ('hard-cardinal-direction', 'east', 'east'),
  ('hard-cardinal-direction', 'west', 'west'),
  ('hard-basic-math-operation', 'addition', 'addition'),
  ('hard-basic-math-operation', 'addition', 'add'),
  ('hard-basic-math-operation', 'addition', 'plus'),
  ('hard-basic-math-operation', 'subtraction', 'subtraction'),
  ('hard-basic-math-operation', 'subtraction', 'subtract'),
  ('hard-basic-math-operation', 'subtraction', 'minus'),
  ('hard-basic-math-operation', 'multiplication', 'multiplication'),
  ('hard-basic-math-operation', 'multiplication', 'multiply'),
  ('hard-basic-math-operation', 'multiplication', 'times'),
  ('hard-basic-math-operation', 'division', 'division'),
  ('hard-basic-math-operation', 'division', 'divide'),
  ('hard-layer-earth', 'crust', 'crust'),
  ('hard-layer-earth', 'mantle', 'mantle'),
  ('hard-layer-earth', 'core', 'core'),
  ('hard-type-rock', 'igneous', 'igneous'),
  ('hard-type-rock', 'sedimentary', 'sedimentary'),
  ('hard-type-rock', 'metamorphic', 'metamorphic'),
  ('hard-us-coin', 'penny', 'penny'),
  ('hard-us-coin', 'penny', 'pennies'),
  ('hard-us-coin', 'penny', 'cent'),
  ('hard-us-coin', 'penny', 'cents'),
  ('hard-us-coin', 'nickel', 'nickel'),
  ('hard-us-coin', 'nickel', 'nickels'),
  ('hard-us-coin', 'dime', 'dime'),
  ('hard-us-coin', 'dime', 'dimes'),
  ('hard-us-coin', 'quarter', 'quarter'),
  ('hard-us-coin', 'quarter', 'quarters'),
  ('hard-us-coin', 'dollar', 'dollar'),
  ('hard-us-coin', 'dollar', 'dollars'),
  ('hard-great-lake', 'superior', 'superior'),
  ('hard-great-lake', 'michigan', 'michigan'),
  ('hard-great-lake', 'huron', 'huron'),
  ('hard-great-lake', 'erie', 'erie'),
  ('hard-great-lake', 'ontario', 'ontario'),
  ('hard-kind-precipitation', 'rain', 'rain'),
  ('hard-kind-precipitation', 'snow', 'snow'),
  ('hard-kind-precipitation', 'sleet', 'sleet'),
  ('hard-kind-precipitation', 'hail', 'hail'),
  ('hard-kind-precipitation', 'drizzle', 'drizzle'),
  ('hard-type-angle', 'acute', 'acute'),
  ('hard-type-angle', 'obtuse', 'obtuse'),
  ('hard-type-angle', 'right', 'right'),
  ('hard-type-angle', 'straight', 'straight'),
  ('hard-type-angle', 'reflex', 'reflex'),
  ('hard-part-egg', 'yolk', 'yolk'),
  ('hard-part-egg', 'yolk', 'yolks'),
  ('hard-part-egg', 'white', 'white'),
  ('hard-part-egg', 'white', 'whites'),
  ('hard-part-egg', 'white', 'albumen'),
  ('hard-part-egg', 'shell', 'shell'),
  ('hard-part-egg', 'shell', 'shells'),
  ('hard-phase-moon', 'new', 'new'),
  ('hard-phase-moon', 'full', 'full'),
  ('hard-phase-moon', 'crescent', 'crescent'),
  ('hard-phase-moon', 'gibbous', 'gibbous'),
  ('hard-phase-moon', 'quarter', 'quarter'),
  ('hard-meal-day', 'breakfast', 'breakfast'),
  ('hard-meal-day', 'lunch', 'lunch'),
  ('hard-meal-day', 'dinner', 'dinner'),
  ('hard-meal-day', 'dinner', 'supper'),
  ('hard-meal-day', 'brunch', 'brunch'),
  ('hard-stage-butterflys-life', 'egg', 'egg'),
  ('hard-stage-butterflys-life', 'egg', 'eggs'),
  ('hard-stage-butterflys-life', 'caterpillar', 'caterpillar'),
  ('hard-stage-butterflys-life', 'caterpillar', 'caterpillars'),
  ('hard-stage-butterflys-life', 'caterpillar', 'larva'),
  ('hard-stage-butterflys-life', 'caterpillar', 'larvae'),
  ('hard-stage-butterflys-life', 'pupa', 'pupa'),
  ('hard-stage-butterflys-life', 'pupa', 'chrysalis'),
  ('hard-stage-butterflys-life', 'pupa', 'cocoon'),
  ('hard-stage-butterflys-life', 'butterfly', 'butterfly'),
  ('hard-stage-butterflys-life', 'butterfly', 'adult'),
  ('hard-stage-butterflys-life', 'butterfly', 'butterflies'),
  ('hard-color-us-flag', 'red', 'red'),
  ('hard-color-us-flag', 'white', 'white'),
  ('hard-color-us-flag', 'blue', 'blue'),
  ('hard-us-time-zone', 'eastern', 'eastern'),
  ('hard-us-time-zone', 'central', 'central'),
  ('hard-us-time-zone', 'mountain', 'mountain'),
  ('hard-us-time-zone', 'pacific', 'pacific'),
  ('hard-swimming-stroke', 'freestyle', 'freestyle'),
  ('hard-swimming-stroke', 'freestyle', 'crawl'),
  ('hard-swimming-stroke', 'freestyle', 'frontcrawl'),
  ('hard-swimming-stroke', 'backstroke', 'backstroke'),
  ('hard-swimming-stroke', 'breaststroke', 'breaststroke'),
  ('hard-swimming-stroke', 'butterfly', 'butterfly'),
  ('hard-volcanos-status', 'active', 'active'),
  ('hard-volcanos-status', 'dormant', 'dormant'),
  ('hard-volcanos-status', 'extinct', 'extinct'),
  ('hard-type-galaxy', 'spiral', 'spiral'),
  ('hard-type-galaxy', 'elliptical', 'elliptical'),
  ('hard-type-galaxy', 'irregular', 'irregular'),
  ('hard-face-card', 'jack', 'jack'),
  ('hard-face-card', 'jack', 'jacks'),
  ('hard-face-card', 'jack', 'knave'),
  ('hard-face-card', 'queen', 'queen'),
  ('hard-face-card', 'queen', 'queens'),
  ('hard-face-card', 'king', 'king'),
  ('hard-face-card', 'king', 'kings'),
  ('hard-layer-earths-atmosphere', 'troposphere', 'troposphere'),
  ('hard-layer-earths-atmosphere', 'stratosphere', 'stratosphere'),
  ('hard-layer-earths-atmosphere', 'mesosphere', 'mesosphere'),
  ('hard-layer-earths-atmosphere', 'thermosphere', 'thermosphere'),
  ('hard-layer-earths-atmosphere', 'exosphere', 'exosphere'),
  ('hard-president-carved-mount-rushmore', 'washington', 'washington'),
  ('hard-president-carved-mount-rushmore', 'washington', 'george'),
  ('hard-president-carved-mount-rushmore', 'jefferson', 'jefferson'),
  ('hard-president-carved-mount-rushmore', 'jefferson', 'thomas'),
  ('hard-president-carved-mount-rushmore', 'roosevelt', 'roosevelt'),
  ('hard-president-carved-mount-rushmore', 'roosevelt', 'teddy'),
  ('hard-president-carved-mount-rushmore', 'roosevelt', 'theodore'),
  ('hard-president-carved-mount-rushmore', 'lincoln', 'lincoln'),
  ('hard-president-carved-mount-rushmore', 'lincoln', 'abe'),
  ('hard-president-carved-mount-rushmore', 'lincoln', 'abraham'),
  ('hard-material-three-little-pigs-houses', 'straw', 'straw'),
  ('hard-material-three-little-pigs-houses', 'sticks', 'sticks'),
  ('hard-material-three-little-pigs-houses', 'sticks', 'wood'),
  ('hard-material-three-little-pigs-houses', 'sticks', 'twigs'),
  ('hard-material-three-little-pigs-houses', 'bricks', 'bricks'),
  ('hard-material-three-little-pigs-houses', 'bricks', 'brick'),
  ('hard-food-group', 'fruits', 'fruits'),
  ('hard-food-group', 'fruits', 'fruit'),
  ('hard-food-group', 'vegetables', 'vegetables'),
  ('hard-food-group', 'vegetables', 'vegetable'),
  ('hard-food-group', 'vegetables', 'veggies'),
  ('hard-food-group', 'grains', 'grains'),
  ('hard-food-group', 'grains', 'grain'),
  ('hard-food-group', 'protein', 'protein'),
  ('hard-food-group', 'protein', 'proteins'),
  ('hard-food-group', 'protein', 'meat'),
  ('hard-food-group', 'dairy', 'dairy'),
  ('hard-classical-element', 'earth', 'earth'),
  ('hard-classical-element', 'air', 'air'),
  ('hard-classical-element', 'air', 'wind'),
  ('hard-classical-element', 'fire', 'fire'),
  ('hard-classical-element', 'water', 'water'),
  ('hard-result-game', 'win', 'win'),
  ('hard-result-game', 'win', 'won'),
  ('hard-result-game', 'win', 'victory'),
  ('hard-result-game', 'lose', 'lose'),
  ('hard-result-game', 'lose', 'loss'),
  ('hard-result-game', 'lose', 'lost'),
  ('hard-result-game', 'lose', 'defeat'),
  ('hard-result-game', 'draw', 'draw'),
  ('hard-result-game', 'draw', 'tie'),
  ('hard-result-game', 'draw', 'tied'),
  ('hard-base-baseball', 'first', 'first'),
  ('hard-base-baseball', 'first', '1st'),
  ('hard-base-baseball', 'first', '1'),
  ('hard-base-baseball', 'first', 'firstbase'),
  ('hard-base-baseball', 'second', 'second'),
  ('hard-base-baseball', 'second', '2nd'),
  ('hard-base-baseball', 'second', '2'),
  ('hard-base-baseball', 'second', 'secondbase'),
  ('hard-base-baseball', 'third', 'third'),
  ('hard-base-baseball', 'third', '3rd'),
  ('hard-base-baseball', 'third', '3'),
  ('hard-base-baseball', 'third', 'thirdbase'),
  ('hard-base-baseball', 'home', 'home'),
  ('hard-base-baseball', 'home', 'homeplate'),
  ('hard-base-baseball', 'home', 'homebase'),
  ('hard-olympic-medal', 'gold', 'gold'),
  ('hard-olympic-medal', 'silver', 'silver'),
  ('hard-olympic-medal', 'bronze', 'bronze'),
  ('hard-type-blood-vessel', 'artery', 'artery'),
  ('hard-type-blood-vessel', 'artery', 'arteries'),
  ('hard-type-blood-vessel', 'vein', 'vein'),
  ('hard-type-blood-vessel', 'vein', 'veins'),
  ('hard-type-blood-vessel', 'capillary', 'capillary'),
  ('hard-type-blood-vessel', 'capillary', 'capillaries'),
  ('hard-month-30-days', 'april', 'april'),
  ('hard-month-30-days', 'april', 'apr'),
  ('hard-month-30-days', 'june', 'june'),
  ('hard-month-30-days', 'june', 'jun'),
  ('hard-month-30-days', 'september', 'september'),
  ('hard-month-30-days', 'september', 'sept'),
  ('hard-month-30-days', 'september', 'sep'),
  ('hard-month-30-days', 'november', 'november'),
  ('hard-month-30-days', 'november', 'nov'),
  ('hard-prime-number-below-ten', 'two', 'two'),
  ('hard-prime-number-below-ten', 'two', '2'),
  ('hard-prime-number-below-ten', 'three', 'three'),
  ('hard-prime-number-below-ten', 'three', '3'),
  ('hard-prime-number-below-ten', 'five', 'five'),
  ('hard-prime-number-below-ten', 'five', '5'),
  ('hard-prime-number-below-ten', 'seven', 'seven'),
  ('hard-prime-number-below-ten', 'seven', '7'),
  ('hard-letter-word-larry', 'l', 'l'),
  ('hard-letter-word-larry', 'a', 'a'),
  ('hard-letter-word-larry', 'r', 'r'),
  ('hard-letter-word-larry', 'y', 'y'),
  ('coin-heads-or-tails', 'heads', 'heads'),
  ('coin-heads-or-tails', 'heads', 'head'),
  ('coin-heads-or-tails', 'tails', 'tails'),
  ('coin-heads-or-tails', 'tails', 'tail'),
  ('coin-yes-or-no', 'yes', 'yes'),
  ('coin-yes-or-no', 'yes', 'y'),
  ('coin-yes-or-no', 'yes', 'yeah'),
  ('coin-yes-or-no', 'yes', 'yep'),
  ('coin-yes-or-no', 'no', 'no'),
  ('coin-yes-or-no', 'no', 'n'),
  ('coin-yes-or-no', 'no', 'nope'),
  ('coin-sweet-or-salty', 'sweet', 'sweet'),
  ('coin-sweet-or-salty', 'salty', 'salty'),
  ('coin-hot-or-cold', 'hot', 'hot'),
  ('coin-hot-or-cold', 'cold', 'cold'),
  ('coin-day-or-night', 'day', 'day'),
  ('coin-day-or-night', 'night', 'night'),
  ('coin-left-or-right', 'left', 'left'),
  ('coin-left-or-right', 'right', 'right'),
  ('coin-up-or-down', 'up', 'up'),
  ('coin-up-or-down', 'down', 'down'),
  ('coin-cats-or-dogs', 'cat', 'cat'),
  ('coin-cats-or-dogs', 'cat', 'cats'),
  ('coin-cats-or-dogs', 'dog', 'dog'),
  ('coin-cats-or-dogs', 'dog', 'dogs'),
  ('coin-summer-or-winter', 'summer', 'summer'),
  ('coin-summer-or-winter', 'winter', 'winter'),
  ('coin-big-or-small', 'big', 'big'),
  ('coin-big-or-small', 'big', 'large'),
  ('coin-big-or-small', 'small', 'small'),
  ('coin-big-or-small', 'small', 'little'),
  ('coin-black-or-white', 'black', 'black'),
  ('coin-black-or-white', 'white', 'white'),
  ('coin-fast-or-slow', 'fast', 'fast'),
  ('coin-fast-or-slow', 'fast', 'quick'),
  ('coin-fast-or-slow', 'slow', 'slow'),
  ('coin-stop-or-go', 'stop', 'stop'),
  ('coin-stop-or-go', 'go', 'go'),
  ('coin-true-or-false', 'true', 'true'),
  ('coin-true-or-false', 'true', 't'),
  ('coin-true-or-false', 'false', 'false'),
  ('coin-true-or-false', 'false', 'f'),
  ('coin-odd-or-even', 'odd', 'odd'),
  ('coin-odd-or-even', 'even', 'even'),
  ('coin-sun-or-moon', 'sun', 'sun'),
  ('coin-sun-or-moon', 'moon', 'moon'),
  ('coin-land-or-sea', 'land', 'land'),
  ('coin-land-or-sea', 'sea', 'sea'),
  ('coin-land-or-sea', 'sea', 'ocean'),
  ('coin-fire-or-ice', 'fire', 'fire'),
  ('coin-fire-or-ice', 'ice', 'ice'),
  ('coin-beach-or-mountains', 'beach', 'beach'),
  ('coin-beach-or-mountains', 'mountains', 'mountains'),
  ('coin-beach-or-mountains', 'mountains', 'mountain'),
  ('coin-sunrise-or-sunset', 'sunrise', 'sunrise'),
  ('coin-sunrise-or-sunset', 'sunset', 'sunset'),
  ('coin-saturday-or-sunday', 'saturday', 'saturday'),
  ('coin-saturday-or-sunday', 'saturday', 'sat'),
  ('coin-saturday-or-sunday', 'sunday', 'sunday'),
  ('coin-saturday-or-sunday', 'sunday', 'sun'),
  ('coin-pen-or-pencil', 'pen', 'pen'),
  ('coin-pen-or-pencil', 'pen', 'pens'),
  ('coin-pen-or-pencil', 'pencil', 'pencil'),
  ('coin-pen-or-pencil', 'pencil', 'pencils'),
  ('coin-tea-or-coffee', 'tea', 'tea'),
  ('coin-tea-or-coffee', 'coffee', 'coffee'),
  ('coin-pizza-or-burgers', 'pizza', 'pizza'),
  ('coin-pizza-or-burgers', 'pizza', 'pizzas'),
  ('coin-pizza-or-burgers', 'burgers', 'burgers'),
  ('coin-pizza-or-burgers', 'burgers', 'burger'),
  ('coin-pizza-or-burgers', 'burgers', 'hamburger'),
  ('coin-pizza-or-burgers', 'burgers', 'hamburgers'),
  ('coin-spring-or-autumn', 'spring', 'spring'),
  ('coin-spring-or-autumn', 'autumn', 'autumn'),
  ('coin-spring-or-autumn', 'autumn', 'fall'),
  ('coin-cake-or-pie', 'cake', 'cake'),
  ('coin-cake-or-pie', 'cake', 'cakes'),
  ('coin-cake-or-pie', 'pie', 'pie'),
  ('coin-cake-or-pie', 'pie', 'pies'),
  ('coin-chocolate-or-vanilla', 'chocolate', 'chocolate'),
  ('coin-chocolate-or-vanilla', 'vanilla', 'vanilla'),
  ('coin-book-or-movie', 'book', 'book'),
  ('coin-book-or-movie', 'book', 'books'),
  ('coin-book-or-movie', 'movie', 'movie'),
  ('coin-book-or-movie', 'movie', 'movies'),
  ('coin-book-or-movie', 'movie', 'film'),
  ('coin-book-or-movie', 'movie', 'films'),
  ('coin-past-or-future', 'past', 'past'),
  ('coin-past-or-future', 'future', 'future'),
  ('coin-chess-or-checkers', 'chess', 'chess'),
  ('coin-chess-or-checkers', 'checkers', 'checkers'),
  ('coin-chess-or-checkers', 'checkers', 'checker'),
  ('coin-lion-or-tiger', 'lion', 'lion'),
  ('coin-lion-or-tiger', 'lion', 'lions'),
  ('coin-lion-or-tiger', 'tiger', 'tiger'),
  ('coin-lion-or-tiger', 'tiger', 'tigers'),
  ('coin-apple-or-banana', 'apple', 'apple'),
  ('coin-apple-or-banana', 'apple', 'apples'),
  ('coin-apple-or-banana', 'banana', 'banana'),
  ('coin-apple-or-banana', 'banana', 'bananas'),
  ('coin-bus-or-train', 'bus', 'bus'),
  ('coin-bus-or-train', 'bus', 'buses'),
  ('coin-bus-or-train', 'train', 'train'),
  ('coin-bus-or-train', 'train', 'trains'),
  ('coin-plane-or-boat', 'plane', 'plane'),
  ('coin-plane-or-boat', 'plane', 'airplane'),
  ('coin-plane-or-boat', 'plane', 'planes'),
  ('coin-plane-or-boat', 'boat', 'boat'),
  ('coin-plane-or-boat', 'boat', 'boats'),
  ('coin-plane-or-boat', 'boat', 'ship'),
  ('coin-piano-or-guitar', 'piano', 'piano'),
  ('coin-piano-or-guitar', 'piano', 'pianos'),
  ('coin-piano-or-guitar', 'guitar', 'guitar'),
  ('coin-piano-or-guitar', 'guitar', 'guitars'),
  ('coin-solar-or-lunar-eclipse', 'solar', 'solar'),
  ('coin-solar-or-lunar-eclipse', 'lunar', 'lunar'),
  ('coin-clockwise-or-counterclockwise', 'clockwise', 'clockwise'),
  ('coin-clockwise-or-counterclockwise', 'counterclockwise', 'counterclockwise'),
  ('coin-clockwise-or-counterclockwise', 'counterclockwise', 'anticlockwise'),
  ('coin-canada-or-mexico', 'canada', 'canada'),
  ('coin-canada-or-mexico', 'mexico', 'mexico'),
  ('coin-numerator-or-denominator', 'numerator', 'numerator'),
  ('coin-numerator-or-denominator', 'denominator', 'denominator'),
  ('coin-high-or-low-tide', 'high', 'high'),
  ('coin-high-or-low-tide', 'low', 'low');
-- END GENERATED SEED

-- Uniform integer in [0, p_n) from the CSPRNG, with rejection sampling.
CREATE OR REPLACE FUNCTION game_private.jinx_rand (
  p_n integer
)
  RETURNS integer
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_bytes bytea;
  v_value bigint;
  v_limit bigint;
begin
  if p_n is null or p_n < 1 then raise exception 'Invalid random range.'; end if;
  v_limit := (4294967296 / p_n) * p_n;
  loop
    v_bytes := extensions.gen_random_bytes(4);
    v_value := (get_byte(v_bytes,0)::bigint << 24) | (get_byte(v_bytes,1)::bigint << 16)
             | (get_byte(v_bytes,2)::bigint << 8) | get_byte(v_bytes,3)::bigint;
    exit when v_value < v_limit;
  end loop;
  return (v_value % p_n)::integer;
end;
$function$;

CREATE OR REPLACE FUNCTION game_private.jinx_rule (
  p_key text
)
  RETURNS integer
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select r.value from game_private.jinx_rules r where r.key = p_key;
$function$;

-- The shared answer rule. The game client implements the same steps and both are
-- tested against one table of cases: keep 100 characters, NFD and drop combining
-- marks, lowercase ASCII, keep only a-z 0-9 and ASCII whitespace, trim, then
-- reject empty, inner whitespace and more than 24 characters.
CREATE OR REPLACE FUNCTION game_private.jinx_normalize (
  p_input text
)
  RETURNS text
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v text;
begin
  if p_input is null then return null; end if;
  v := left(p_input, 100);
  v := regexp_replace(normalize(v, NFD), '[̀-ͯ]', '', 'g');
  v := translate(v, 'ABCDEFGHIJKLMNOPQRSTUVWXYZ', 'abcdefghijklmnopqrstuvwxyz');
  v := regexp_replace(v, '[^a-z0-9 \t\n\r\f\v]', '', 'g');
  v := regexp_replace(v, '^[ \t\n\r\f\v]+|[ \t\n\r\f\v]+$', '', 'g');
  if v = '' or length(v) > 24 or v ~ '[ \t\n\r\f\v]' then return null; end if;
  return v;
end;
$function$;

-- Pure scoring of one question. p_answers maps seat -> canonical word for the
-- players who answered. Returns the per-seat points, who was jinxed, who was
-- alone on a word, and whether the question is void (Larry gave no answer).
CREATE OR REPLACE FUNCTION game_private.jinx_score (
  p_tier    text,
  p_mystery boolean,
  p_larry   smallint,
  p_answers jsonb
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_word text := p_answers->>(p_larry::text);
  v_per integer;
  v_avoid integer;
  v_n integer := 0;
  v_j integer := 0;
  v_delta integer;
  v_sweep boolean := false;
  v_deltas jsonb := '{}'::jsonb;
  v_jinxed jsonb := '[]'::jsonb;
  v_lone jsonb := '[]'::jsonb;
  r record;
begin
  if v_word is null then
    return jsonb_build_object('void',true,'larry_word',null,'sweep',false,'deltas','{}'::jsonb,'jinxed','[]'::jsonb,'lone','[]'::jsonb);
  end if;
  select s.larry, s.avoider into strict v_per, v_avoid from game_private.jinx_scoring s where s.tier = p_tier;
  for r in select e.key::smallint as seat, e.value as word from jsonb_each_text(p_answers) e where e.key::smallint <> p_larry order by e.key::smallint loop
    v_n := v_n + 1;
    if r.word = v_word then
      v_j := v_j + 1;
      v_jinxed := v_jinxed || to_jsonb(r.seat);
      v_deltas := v_deltas || jsonb_build_object(r.seat::text, 0);
    end if;
  end loop;
  v_delta := v_j * v_per;
  if v_n >= 2 and v_j = v_n then
    v_sweep := true;
    v_delta := v_delta + game_private.jinx_rule('sweep');
  end if;
  v_deltas := v_deltas || jsonb_build_object(p_larry::text, v_delta);
  for r in select e.key::smallint as seat, e.value as word from jsonb_each_text(p_answers) e where e.key::smallint <> p_larry and e.value <> v_word order by e.key::smallint loop
    v_delta := v_avoid;
    if exists (select 1 from jsonb_each_text(p_answers) o where o.key::smallint not in (p_larry, r.seat) and o.value = r.word) then
      v_delta := v_delta + game_private.jinx_rule('pack');
    end if;
    if p_mystery then v_delta := v_delta + game_private.jinx_rule('mystery'); end if;
    v_deltas := v_deltas || jsonb_build_object(r.seat::text, v_delta);
  end loop;
  for r in select e.key::smallint as seat from jsonb_each_text(p_answers) e
    where (select count(*) from jsonb_each_text(p_answers) o where o.value = e.value) = 1 order by e.key::smallint loop
    v_lone := v_lone || to_jsonb(r.seat);
  end loop;
  return jsonb_build_object('void',false,'larry_word',v_word,'sweep',v_sweep,'deltas',v_deltas,'jinxed',v_jinxed,'lone',v_lone);
end;
$function$;

-- The tier of each question slot in a round.
CREATE OR REPLACE FUNCTION game_private.jinx_tier_plan (
  p_difficulty text,
  p_n          integer
)
  RETURNS text[]
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_tiers text[] := array['easy','medium','hard','coin'];
  v_plan text[] := '{}';
begin
  if p_difficulty = 'ramp' then
    return case p_n
      when 3 then array['easy','medium','hard']
      when 4 then array['easy','medium','hard','coin']
      else array['easy','easy','medium','hard','coin'] end;
  elsif p_difficulty = 'chaos' then
    for v_i in 1..p_n loop
      v_plan := v_plan || v_tiers[game_private.jinx_rand(4) + 1];
    end loop;
    return v_plan;
  end if;
  return array_fill(p_difficulty, array[p_n]);
end;
$function$;

-- Picks one question per slot: unused in the match, a different category from
-- the other questions of the round, from the slot's tier. When a tier has run
-- out, the nearest tier stands in; categories are relaxed before repeating.
CREATE OR REPLACE FUNCTION game_private.jinx_pick (
  p_used  text[],
  p_tiers text[]
)
  RETURNS text[]
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_out text[] := '{}';
  v_cats text[] := '{}';
  v_order text[];
  v_tier text;
  v_count integer;
  v_pick text;
  v_stage integer;
  v_slot integer;
begin
  for v_slot in 1..cardinality(p_tiers) loop
    v_order := case p_tiers[v_slot]
      when 'easy' then array['easy','medium','hard','coin']
      when 'medium' then array['medium','easy','hard','coin']
      when 'hard' then array['hard','medium','coin','easy']
      else array['coin','hard','medium','easy'] end;
    v_pick := null;
    -- Stage 1: unused and a new category. 2: unused. 3: a new category. 4: anything.
    for v_stage in 1..4 loop
      foreach v_tier in array v_order loop
        select count(*) into v_count from game_private.jinx_questions q
          where q.tier = v_tier
            and (v_stage in (3,4) or q.id <> all(p_used || v_out))
            and (v_stage in (2,4) or q.category <> all(v_cats));
        if v_count > 0 then
          select q.id into v_pick from game_private.jinx_questions q
            where q.tier = v_tier
              and (v_stage in (3,4) or q.id <> all(p_used || v_out))
              and (v_stage in (2,4) or q.category <> all(v_cats))
            order by q.id offset game_private.jinx_rand(v_count) limit 1;
          exit;
        end if;
      end loop;
      exit when v_pick is not null;
    end loop;
    if v_pick is null then raise exception 'The question bank is empty.'; end if;
    v_out := v_out || v_pick;
    v_cats := v_cats || (select q.category from game_private.jinx_questions q where q.id = v_pick);
  end loop;
  return v_out;
end;
$function$;

CREATE OR REPLACE FUNCTION game_private.jinx_settings_json (
  p_lobby uuid
)
  RETURNS jsonb
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select coalesce(
    (select jsonb_build_object('rounds',m.rounds,'questions',m.qpr,'difficulty',m.difficulty,'seconds',m.seconds,'mode',m.mode)
       from game_private.jinx_matches m where m.lobby_id = p_lobby),
    (select jsonb_build_object('rounds',s.rounds,'questions',s.questions,'difficulty',s.difficulty,'seconds',s.seconds,'mode',s.mode)
       from game_private.jinx_settings s where s.lobby_id = p_lobby),
    jsonb_build_object('rounds',5,'questions',3,'difficulty','ramp','seconds',20,'mode','standard'));
$function$;

-- Safe lobby-level summary for the hub's room snapshot. No secrets.
CREATE OR REPLACE FUNCTION game_private.jinx_summary (
  p_lobby uuid
)
  RETURNS jsonb
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select jsonb_build_object(
    'settings', game_private.jinx_settings_json(p_lobby),
    'match', (select jsonb_build_object('phase',m.phase,'round',m.round,'rounds',m.rounds)
                from game_private.jinx_matches m where m.lobby_id = p_lobby));
$function$;

-- Chooses Larry (never the previous round's Larry) and the round's questions,
-- and opens the intro. The caller holds the lobby lock and has set the round.
CREATE OR REPLACE FUNCTION game_private.jinx_start_round (
  p_lobby uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_m game_private.jinx_matches;
  v_seats smallint[];
  v_larry smallint;
  v_qs text[];
begin
  select * into strict v_m from game_private.jinx_matches where lobby_id = p_lobby;
  select array_agg(p.seat order by p.seat) into v_seats from game_private.jinx_players p
    where p.lobby_id = p_lobby and p.active and p.seat is distinct from v_m.prev_larry;
  if v_seats is null then
    select array_agg(p.seat order by p.seat) into v_seats from game_private.jinx_players p where p.lobby_id = p_lobby and p.active;
  end if;
  v_larry := v_seats[game_private.jinx_rand(cardinality(v_seats)) + 1];
  v_qs := game_private.jinx_pick(v_m.used, game_private.jinx_tier_plan(v_m.difficulty, v_m.qpr));
  delete from game_private.jinx_submissions where lobby_id = p_lobby and round = v_m.round;
  delete from game_private.jinx_results where lobby_id = p_lobby and round = v_m.round;
  update game_private.jinx_players set r_score = 0, r_larry = 0, r_jinxed = 0, r_lone = 0 where lobby_id = p_lobby;
  update game_private.jinx_matches set larry_seat = v_larry, round_qs = v_qs, used = v_m.used || v_qs, qidx = 1,
    phase = 'intro', phase_ends_at = now() + make_interval(secs => game_private.jinx_rule('intro')), rev = rev + 1
    where lobby_id = p_lobby;
end;
$function$;

CREATE OR REPLACE FUNCTION game_private.jinx_begin_question (
  p_lobby uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  update game_private.jinx_matches set phase = 'question', phase_ends_at = now() + make_interval(secs => seconds), rev = rev + 1
    where lobby_id = p_lobby;
end;
$function$;

-- Scores the current question from the locked answers and opens the reveal.
CREATE OR REPLACE FUNCTION game_private.jinx_reveal (
  p_lobby uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_m game_private.jinx_matches;
  v_qid text;
  v_tier text;
  v_answers jsonb;
  v_score jsonb;
begin
  select * into strict v_m from game_private.jinx_matches where lobby_id = p_lobby;
  v_qid := v_m.round_qs[v_m.qidx];
  select q.tier into strict v_tier from game_private.jinx_questions q where q.id = v_qid;
  select coalesce(jsonb_object_agg(s.seat::text, s.canonical), '{}'::jsonb) into v_answers
    from game_private.jinx_submissions s where s.lobby_id = p_lobby and s.round = v_m.round and s.qidx = v_m.qidx;
  v_score := game_private.jinx_score(v_tier, v_m.mode = 'mystery', v_m.larry_seat, v_answers);
  insert into game_private.jinx_results(lobby_id, round, qidx, question_id, tier, larry_seat, voided, larry_word, answers, deltas, jinxed, lone)
    values (p_lobby, v_m.round, v_m.qidx, v_qid, v_tier, v_m.larry_seat, (v_score->>'void')::boolean, v_score->>'larry_word',
            v_answers, v_score->'deltas', v_score->'jinxed', v_score->'lone');
  update game_private.jinx_players p set
    r_score = p.r_score + coalesce((v_score->'deltas'->>(p.seat::text))::integer, 0),
    r_larry = p.r_larry + case when p.seat = v_m.larry_seat then coalesce((v_score->'deltas'->>(p.seat::text))::integer, 0) else 0 end,
    r_jinxed = p.r_jinxed + case when v_score->'jinxed' @> to_jsonb(p.seat) then 1 else 0 end,
    r_lone = p.r_lone + case when v_score->'lone' @> to_jsonb(p.seat) then 1 else 0 end
    where p.lobby_id = p_lobby;
  update game_private.jinx_matches set phase = 'reveal', phase_ends_at = now() + make_interval(secs => game_private.jinx_rule('reveal')),
    rev = rev + 1 where lobby_id = p_lobby;
end;
$function$;

-- Moves the round's points onto the scoreboard.
CREATE OR REPLACE FUNCTION game_private.jinx_commit_round (
  p_lobby uuid
)
  RETURNS void
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  update game_private.jinx_players set score = score + r_score, as_larry = as_larry + r_larry,
    jinxed = jinxed + r_jinxed, lone = lone + r_lone, r_score = 0, r_larry = 0, r_jinxed = 0, r_lone = 0
    where lobby_id = p_lobby;
$function$;

CREATE OR REPLACE FUNCTION game_private.jinx_end_round (
  p_lobby uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  perform game_private.jinx_commit_round(p_lobby);
  update game_private.jinx_matches set phase = 'round_end', phase_ends_at = now() + make_interval(secs => game_private.jinx_rule('round_end')),
    rev = rev + 1 where lobby_id = p_lobby;
end;
$function$;

-- Ends the match: the highest total wins and ties share the win.
CREATE OR REPLACE FUNCTION game_private.jinx_finish (
  p_lobby uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_winners smallint[];
  v_awards jsonb := '{}'::jsonb;
  v_best jsonb;
begin
  perform game_private.jinx_commit_round(p_lobby);
  select array_agg(p.seat order by p.seat) into v_winners from game_private.jinx_players p
    where p.lobby_id = p_lobby and p.score = (select max(x.score) from game_private.jinx_players x where x.lobby_id = p_lobby);
  select case when count(*) = 0 then null else jsonb_build_object('seats', jsonb_agg(p.seat order by p.seat), 'value', max(p.as_larry)) end into v_best from game_private.jinx_players p
    where p.lobby_id = p_lobby and p.as_larry > 0 and p.as_larry = (select max(x.as_larry) from game_private.jinx_players x where x.lobby_id = p_lobby);
  v_awards := v_awards || jsonb_build_object('best_larry', v_best);
  select case when count(*) = 0 then null else jsonb_build_object('seats', jsonb_agg(p.seat order by p.seat), 'value', max(p.jinxed)) end into v_best from game_private.jinx_players p
    where p.lobby_id = p_lobby and p.jinxed > 0 and p.jinxed = (select max(x.jinxed) from game_private.jinx_players x where x.lobby_id = p_lobby);
  v_awards := v_awards || jsonb_build_object('jinx_magnet', v_best);
  select case when count(*) = 0 then null else jsonb_build_object('seats', jsonb_agg(p.seat order by p.seat), 'value', max(p.lone)) end into v_best from game_private.jinx_players p
    where p.lobby_id = p_lobby and p.lone > 0 and p.lone = (select max(x.lone) from game_private.jinx_players x where x.lobby_id = p_lobby);
  v_awards := v_awards || jsonb_build_object('lone_wolf', v_best);
  update game_private.jinx_matches set phase = 'finished', phase_ends_at = null, winners = coalesce(v_winners, '{}'),
    awards = v_awards, rev = rev + 1 where lobby_id = p_lobby;
  update game_private.lobbies set status = 'finished', closed_at = now() where id = p_lobby and status = 'playing';
  perform game_private.sync_summary(p_lobby);
end;
$function$;

-- True when every active player has locked in the current question.
CREATE OR REPLACE FUNCTION game_private.jinx_all_locked (
  p_lobby uuid
)
  RETURNS boolean
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select not exists (
    select 1 from game_private.jinx_players p, game_private.jinx_matches m
    where p.lobby_id = p_lobby and m.lobby_id = p_lobby and p.active
      and not exists (select 1 from game_private.jinx_submissions s
        where s.lobby_id = p_lobby and s.round = m.round and s.qidx = m.qidx and s.seat = p.seat));
$function$;

-- Applies due phase changes under the lobby lock. Runs on every read and
-- action and from the minute cleanup, as poker does. Returns true if it moved.
CREATE OR REPLACE FUNCTION game_private.jinx_tick (
  p_lobby uuid
)
  RETURNS boolean
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_m game_private.jinx_matches;
begin
  select * into v_m from game_private.jinx_matches where lobby_id = p_lobby;
  if not found or v_m.phase = 'finished' then return false; end if;
  if v_m.phase = 'question' then
    if v_m.phase_ends_at <= now() or game_private.jinx_all_locked(p_lobby) then
      perform game_private.jinx_reveal(p_lobby);
      return true;
    end if;
    return false;
  end if;
  if v_m.phase_ends_at is null or v_m.phase_ends_at > now() then return false; end if;
  if v_m.phase = 'intro' then
    perform game_private.jinx_begin_question(p_lobby);
  elsif v_m.phase = 'reveal' then
    if v_m.qidx < v_m.qpr then
      update game_private.jinx_matches set qidx = qidx + 1 where lobby_id = p_lobby;
      perform game_private.jinx_begin_question(p_lobby);
    else
      perform game_private.jinx_end_round(p_lobby);
    end if;
  elsif v_m.round >= v_m.rounds then
    perform game_private.jinx_finish(p_lobby);
  else
    update game_private.jinx_matches set round = round + 1, prev_larry = larry_seat where lobby_id = p_lobby;
    perform game_private.jinx_start_round(p_lobby);
  end if;
  return true;
end;
$function$;

-- Removes a player from a running match: they leave the lobby, keep their score
-- on the board, and the match adapts. Larry leaving cancels the round (no
-- points) and starts a new one with a new Larry. Fewer than three players left
-- ends the match. The host moves to the lowest remaining seat.
CREATE OR REPLACE FUNCTION game_private.jinx_depart (
  p_lobby uuid,
  p_user  uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_m game_private.jinx_matches;
  v_p game_private.jinx_players;
  v_active integer;
  v_cancel boolean;
  v_host uuid;
begin
  select * into v_p from game_private.jinx_players where lobby_id = p_lobby and user_id = p_user and active;
  if not found then return; end if;
  select * into strict v_m from game_private.jinx_matches where lobby_id = p_lobby;
  update game_private.jinx_players set active = false where lobby_id = p_lobby and seat = v_p.seat;
  delete from game_private.connections where lobby_id = p_lobby and user_id = p_user;
  delete from game_private.memberships where lobby_id = p_lobby and user_id = p_user;
  if (select l.host_id from game_private.lobbies l where l.id = p_lobby) = p_user then
    select m.user_id into v_host from game_private.memberships m where m.lobby_id = p_lobby order by m.seat limit 1;
    if v_host is null then
      perform game_private.close_lobby(p_lobby, 'The table is empty.');
    else
      update game_private.lobbies set host_id = v_host where id = p_lobby;
    end if;
  end if;
  if v_m.phase <> 'finished' then
    select count(*) into v_active from game_private.jinx_players where lobby_id = p_lobby and active;
    v_cancel := v_p.seat = v_m.larry_seat and v_m.phase in ('intro','question','reveal');
    if v_cancel then
      update game_private.jinx_players set r_score = 0, r_larry = 0, r_jinxed = 0, r_lone = 0 where lobby_id = p_lobby;
      delete from game_private.jinx_submissions where lobby_id = p_lobby and round = v_m.round;
      delete from game_private.jinx_results where lobby_id = p_lobby and round = v_m.round;
      update game_private.jinx_matches set restarts = restarts + 1 where lobby_id = p_lobby;
    end if;
    if v_active < game_private.jinx_rule('min_players') then
      perform game_private.jinx_finish(p_lobby);
    elsif v_cancel then
      perform game_private.jinx_start_round(p_lobby);
    elsif v_m.phase = 'question' and game_private.jinx_all_locked(p_lobby) then
      perform game_private.jinx_reveal(p_lobby);
    end if;
  end if;
  perform game_private.sync_summary(p_lobby);
end;
$function$;

-- Creates the match from the lobby's members and the host's settings.
CREATE OR REPLACE FUNCTION game_private.jinx_start_match (
  p_lobby uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_rounds smallint;
  v_qpr smallint;
  v_diff text;
  v_secs smallint;
  v_mode text;
begin
  select s.rounds, s.questions, s.difficulty, s.seconds, s.mode into v_rounds, v_qpr, v_diff, v_secs, v_mode
    from game_private.jinx_settings s where s.lobby_id = p_lobby;
  insert into game_private.jinx_matches(lobby_id, rounds, qpr, difficulty, seconds, mode, phase, phase_ends_at)
    values (p_lobby, coalesce(v_rounds, 5), coalesce(v_qpr, 3), coalesce(v_diff, 'ramp'), coalesce(v_secs, 20),
            coalesce(v_mode, 'standard'), 'intro', now());
  insert into game_private.jinx_players(lobby_id, seat, user_id, name)
    select p_lobby, m.seat, m.user_id, m.display_name from game_private.memberships m where m.lobby_id = p_lobby;
  perform game_private.jinx_start_round(p_lobby);
end;
$function$;

-- Answer groups for a reveal. Names (seats) and the Larry flag only when allowed.
CREATE OR REPLACE FUNCTION game_private.jinx_groups (
  p_answers    jsonb,
  p_larry_word text,
  p_you        smallint,
  p_names      boolean
)
  RETURNS jsonb
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select coalesce(jsonb_agg(g.obj order by g.cnt desc, g.word), '[]'::jsonb) from (
    select x.word, count(*) as cnt,
      jsonb_build_object('word', x.word, 'count', count(*), 'you', coalesce(bool_or(x.seat = p_you), false))
        || case when p_names
             then jsonb_build_object('seats', jsonb_agg(x.seat order by x.seat), 'larry', x.word is not distinct from p_larry_word)
             else '{}'::jsonb end as obj
    from (select e.key::smallint as seat, e.value as word from jsonb_each_text(coalesce(p_answers, '{}'::jsonb)) e) x
    group by x.word) g;
$function$;

-- The caller's view. Never contains another player's answer before the reveal,
-- and in Mystery mode never Larry's seat (to anyone but Larry), the other
-- players' points, or anything that sets Larry's group apart, until round end.
CREATE OR REPLACE FUNCTION game_private.jinx_view_for (
  p_lobby uuid,
  p_actor uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_room game_private.lobbies;
  v_m game_private.jinx_matches;
  v_res game_private.jinx_results;
  v_seat smallint;
  v_mystery boolean;
  v_larry boolean;
  v_phase text;
  v_base jsonb;
  v_players jsonb;
  v_me jsonb;
  v_question jsonb := null;
  v_reveal jsonb := null;
  v_summary jsonb := null;
  v_scores jsonb := null;
  v_final jsonb := null;
  v_show_larry boolean;
begin
  select * into strict v_room from game_private.lobbies where id = p_lobby;
  v_base := jsonb_build_object('lobby_id', p_lobby, 'lobby_status', v_room.status, 'host', v_room.host_id = p_actor,
    'server_now', (extract(epoch from clock_timestamp()) * 1000)::bigint, 'settings', game_private.jinx_settings_json(p_lobby));
  select * into v_m from game_private.jinx_matches where lobby_id = p_lobby;
  if not found then return v_base || jsonb_build_object('match', null); end if;
  select p.seat into v_seat from game_private.jinx_players p where p.lobby_id = p_lobby and p.user_id = p_actor;
  v_mystery := v_m.mode = 'mystery';
  v_larry := v_seat is not null and v_seat = v_m.larry_seat;
  v_phase := v_m.phase;
  v_show_larry := v_phase in ('intro','question','reveal','round_end') and (not v_mystery or v_larry or v_phase = 'round_end');

  select coalesce(jsonb_agg(jsonb_build_object(
      'seat', p.seat, 'name', p.name, 'active', p.active,
      'connected', p.active and exists (select 1 from game_private.connections c where c.lobby_id = p_lobby and c.user_id = p.user_id and c.expires_at > now()),
      'submitted', v_phase in ('question','reveal') and exists (select 1 from game_private.jinx_submissions s
        where s.lobby_id = p_lobby and s.round = v_m.round and s.qidx = v_m.qidx and s.seat = p.seat))
    order by p.seat), '[]'::jsonb) into v_players
    from game_private.jinx_players p where p.lobby_id = p_lobby;

  v_me := jsonb_build_object('seat', v_seat, 'role', case when v_larry then 'larry' else 'player' end,
    'submitted', v_phase in ('question','reveal') and exists (select 1 from game_private.jinx_submissions s
      where s.lobby_id = p_lobby and s.round = v_m.round and s.qidx = v_m.qidx and s.seat = v_seat),
    'answer', case when v_phase in ('question','reveal') then (select jsonb_build_object('typed', s.typed, 'word', s.canonical)
      from game_private.jinx_submissions s where s.lobby_id = p_lobby and s.round = v_m.round and s.qidx = v_m.qidx and s.seat = v_seat) end);

  if v_phase in ('question','reveal') then
    select jsonb_build_object('id', q.id, 'prompt', q.prompt, 'tier', q.tier, 'number', v_m.qidx, 'total', v_m.qpr,
      'valid', (select coalesce(jsonb_agg(jsonb_build_object('word', c.canonical, 'also', c.also) order by c.canonical), '[]'::jsonb)
        from (select a.canonical, coalesce(jsonb_agg(a.alias order by a.alias) filter (where a.alias <> a.canonical), '[]'::jsonb) as also
                from game_private.jinx_answers a where a.question_id = q.id group by a.canonical) c))
      into v_question from game_private.jinx_questions q where q.id = v_m.round_qs[v_m.qidx];
  end if;

  if v_phase = 'reveal' then
    select * into v_res from game_private.jinx_results where lobby_id = p_lobby and round = v_m.round and qidx = v_m.qidx;
    if found then
      v_reveal := jsonb_build_object('number', v_m.qidx, 'voided', v_res.voided,
          'groups', game_private.jinx_groups(v_res.answers, v_res.larry_word, v_seat, not v_mystery),
          'answered', v_seat is not null and v_res.answers ? (v_seat::text),
          'my_delta', coalesce((v_res.deltas->>(v_seat::text))::integer, 0))
        || case when not v_mystery then jsonb_build_object('larry_word', v_res.larry_word, 'deltas', v_res.deltas)
                when v_larry then jsonb_build_object('larry_word', v_res.larry_word)
                else '{}'::jsonb end;
    end if;
  end if;

  if v_phase = 'round_end' then
    select jsonb_build_object('round', v_m.round, 'larry_seat', v_m.larry_seat,
      'questions', coalesce(jsonb_agg(jsonb_build_object('number', r.qidx, 'prompt', q.prompt, 'tier', r.tier, 'voided', r.voided,
        'larry_word', r.larry_word, 'groups', game_private.jinx_groups(r.answers, r.larry_word, v_seat, true), 'deltas', r.deltas)
        order by r.qidx), '[]'::jsonb))
      into v_summary
      from game_private.jinx_results r join game_private.jinx_questions q on q.id = r.question_id
      where r.lobby_id = p_lobby and r.round = v_m.round;
  end if;

  if not v_mystery or v_phase in ('round_end','finished') then
    select coalesce(jsonb_agg(jsonb_build_object('seat', p.seat, 'name', p.name, 'active', p.active,
        'score', p.score + case when v_phase in ('intro','question','reveal') then p.r_score else 0 end)
        || case when v_phase = 'finished' then jsonb_build_object('as_larry', p.as_larry, 'jinxed', p.jinxed, 'lone', p.lone) else '{}'::jsonb end
        order by p.seat), '[]'::jsonb) into v_scores
      from game_private.jinx_players p where p.lobby_id = p_lobby;
  end if;

  if v_phase = 'finished' then
    v_final := jsonb_build_object('winners', to_jsonb(v_m.winners), 'awards', v_m.awards);
  end if;

  return v_base || jsonb_build_object('match', jsonb_build_object(
    'match_id', v_m.match_id, 'rev', v_m.rev, 'phase', v_phase,
    'phase_ends_at', case when v_m.phase_ends_at is null then null else (extract(epoch from v_m.phase_ends_at) * 1000)::bigint end,
    'round', v_m.round, 'rounds', v_m.rounds, 'qnum', v_m.qidx, 'qtotal', v_m.qpr, 'mode', v_m.mode, 'seconds', v_m.seconds,
    'restarts', v_m.restarts, 'you', v_seat,
    'larry_seat', case when v_show_larry then v_m.larry_seat else null end,
    'me', v_me, 'players', v_players, 'question', v_question, 'reveal', v_reveal,
    'round_summary', v_summary, 'scores', v_scores, 'final', v_final));
end;
$function$;

CREATE OR REPLACE FUNCTION game_private.jinx_view (
  p_lobby uuid
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_actor uuid := game_private.valid_actor();
  v_room game_private.lobbies;
begin
  if v_actor is null then raise exception 'Your session ended. Sign in again.' using errcode = 'PT401'; end if;
  perform game_private.consume_budget(v_actor);
  select * into v_room from game_private.lobbies where id = p_lobby for update;
  if not found or v_room.game_id <> 'jinx-larry' then raise exception 'Lobby not found.' using errcode = 'P0002'; end if;
  if not exists (select 1 from game_private.memberships m where m.lobby_id = p_lobby and m.user_id = v_actor) then
    raise exception 'You are not a member of this lobby.' using errcode = '42501';
  end if;
  if v_room.status = 'playing' then perform game_private.jinx_tick(p_lobby); end if;
  return game_private.jinx_view_for(p_lobby, v_actor);
end;
$function$;

CREATE OR REPLACE FUNCTION game_private.jinx_action (
  p_lobby    uuid,
  p_revision integer,
  p_action   text,
  p_payload  jsonb
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_actor uuid := game_private.valid_actor();
  v_room game_private.lobbies;
  v_m game_private.jinx_matches;
  v_seat smallint;
  v_rounds smallint;
  v_qpr smallint;
  v_diff text;
  v_secs smallint;
  v_mode text;
  v_num numeric;
  v_key text;
  v_typed text;
  v_canon text;
begin
  if v_actor is null then raise exception 'Your session ended. Sign in again.' using errcode = 'PT401'; end if;
  if p_action is null or p_action not in ('configure','submit') then
    raise exception 'Unknown action.' using errcode = '22023';
  end if;
  perform game_private.consume_budget(v_actor);
  select * into v_room from game_private.lobbies where id = p_lobby for update;
  if not found or v_room.game_id <> 'jinx-larry' then raise exception 'Lobby not found.' using errcode = 'P0002'; end if;
  if not exists (select 1 from game_private.memberships m where m.lobby_id = p_lobby and m.user_id = v_actor) then
    raise exception 'You are not a member of this lobby.' using errcode = '42501';
  end if;

  if p_action = 'configure' then
    if v_room.host_id <> v_actor then raise exception 'Only the host can change match settings.' using errcode = '42501'; end if;
    if v_room.status <> 'waiting' then raise exception 'Settings lock when the match starts.' using errcode = '55000'; end if;
    if p_payload is null or jsonb_typeof(p_payload) <> 'object' then raise exception 'Settings are required.' using errcode = '22023'; end if;
    for v_key in select k from jsonb_object_keys(p_payload) k loop
      if v_key not in ('rounds','questions','difficulty','seconds','mode') then
        raise exception 'Unknown setting.' using errcode = '22023';
      end if;
    end loop;
    select s.rounds, s.questions, s.difficulty, s.seconds, s.mode into v_rounds, v_qpr, v_diff, v_secs, v_mode
      from game_private.jinx_settings s where s.lobby_id = p_lobby;
    v_rounds := coalesce(v_rounds, 5); v_qpr := coalesce(v_qpr, 3); v_diff := coalesce(v_diff, 'ramp');
    v_secs := coalesce(v_secs, 20); v_mode := coalesce(v_mode, 'standard');
    if p_payload ? 'rounds' then
      if jsonb_typeof(p_payload->'rounds') <> 'number' then raise exception 'Choose 5, 10 or 15 rounds.' using errcode = '22023'; end if;
      v_num := (p_payload->>'rounds')::numeric;
      if v_num not in (5,10,15) then raise exception 'Choose 5, 10 or 15 rounds.' using errcode = '22023'; end if;
      v_rounds := v_num::smallint;
    end if;
    if p_payload ? 'questions' then
      if jsonb_typeof(p_payload->'questions') <> 'number' then raise exception 'Choose 3, 4 or 5 questions.' using errcode = '22023'; end if;
      v_num := (p_payload->>'questions')::numeric;
      if v_num not in (3,4,5) then raise exception 'Choose 3, 4 or 5 questions.' using errcode = '22023'; end if;
      v_qpr := v_num::smallint;
    end if;
    if p_payload ? 'seconds' then
      if jsonb_typeof(p_payload->'seconds') <> 'number' then raise exception 'Choose 10, 20 or 30 seconds.' using errcode = '22023'; end if;
      v_num := (p_payload->>'seconds')::numeric;
      if v_num not in (10,20,30) then raise exception 'Choose 10, 20 or 30 seconds.' using errcode = '22023'; end if;
      v_secs := v_num::smallint;
    end if;
    if p_payload ? 'difficulty' then
      if jsonb_typeof(p_payload->'difficulty') <> 'string' or (p_payload->>'difficulty') not in ('easy','medium','hard','coin','ramp','chaos') then
        raise exception 'Unknown difficulty.' using errcode = '22023';
      end if;
      v_diff := p_payload->>'difficulty';
    end if;
    if p_payload ? 'mode' then
      if jsonb_typeof(p_payload->'mode') <> 'string' or (p_payload->>'mode') not in ('standard','mystery') then
        raise exception 'Unknown mode.' using errcode = '22023';
      end if;
      v_mode := p_payload->>'mode';
    end if;
    insert into game_private.jinx_settings(lobby_id, rounds, questions, difficulty, seconds, mode)
      values (p_lobby, v_rounds, v_qpr, v_diff, v_secs, v_mode)
      on conflict (lobby_id) do update set rounds = excluded.rounds, questions = excluded.questions,
        difficulty = excluded.difficulty, seconds = excluded.seconds, mode = excluded.mode;
    return game_private.jinx_view_for(p_lobby, v_actor);
  end if;

  -- submit
  if not (select g.playable from public.game_catalog g where g.id = 'jinx-larry') then
    raise exception 'Don''t Jinx Larry is not enabled.' using errcode = '55000';
  end if;
  if not exists (select 1 from game_private.connections c where c.lobby_id = p_lobby and c.user_id = v_actor and c.expires_at > now()) then
    raise exception 'Your seat is not connected. Reopen the lobby.' using errcode = '42501';
  end if;
  if v_room.status = 'playing' then perform game_private.jinx_tick(p_lobby); end if;
  select * into v_m from game_private.jinx_matches where lobby_id = p_lobby;
  if not found or v_room.status <> 'playing' or v_m.phase <> 'question' or p_revision is distinct from v_m.rev then
    -- Stale request: never replay it; return the fresh view instead.
    return game_private.jinx_view_for(p_lobby, v_actor) || jsonb_build_object('stale', true);
  end if;
  select p.seat into v_seat from game_private.jinx_players p where p.lobby_id = p_lobby and p.user_id = v_actor and p.active;
  if v_seat is null then raise exception 'You are not in this match.' using errcode = '42501'; end if;
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' or jsonb_typeof(p_payload->'answer') is distinct from 'string' then
    raise exception 'Type one word.' using errcode = '22023';
  end if;
  v_typed := game_private.jinx_normalize(p_payload->>'answer');
  if v_typed is null then raise exception 'Type one word.' using errcode = '22023'; end if;
  select a.canonical into v_canon from game_private.jinx_answers a where a.question_id = v_m.round_qs[v_m.qidx] and a.alias = v_typed;
  if v_canon is null then raise exception 'That is not a valid answer.' using errcode = '22023'; end if;
  if exists (select 1 from game_private.jinx_submissions s where s.lobby_id = p_lobby and s.round = v_m.round and s.qidx = v_m.qidx and s.seat = v_seat) then
    raise exception 'Your answer is already locked in.' using errcode = '55000';
  end if;
  insert into game_private.jinx_submissions(lobby_id, round, qidx, seat, canonical, typed)
    values (p_lobby, v_m.round, v_m.qidx, v_seat, v_canon, v_typed);
  if game_private.jinx_all_locked(p_lobby) then perform game_private.jinx_reveal(p_lobby); end if;
  return game_private.jinx_view_for(p_lobby, v_actor);
end;
$function$;

-- Hub room adapter: start, snapshot, leave and lease expiry during a match.
CREATE OR REPLACE FUNCTION game_private.jinx_larry_room_adapter (
  p_event    text,
  p_lobby    uuid,
  p_actor    uuid,
  p_round    integer,
  p_playable boolean
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_room game_private.lobbies;
  v_m game_private.jinx_matches;
  v_connected integer;
  v_user uuid;
begin
  if p_event = 'snapshot' then
    return jsonb_build_object('jinx_larry', game_private.jinx_summary(p_lobby));
  end if;
  if p_event not in ('start','leave','prune','rematch','cancel_rematch') then return null; end if;
  select * into strict v_room from game_private.lobbies where id = p_lobby;
  select * into v_m from game_private.jinx_matches where lobby_id = p_lobby;
  if p_event = 'start' then
    if not p_playable then raise exception 'Don''t Jinx Larry is not enabled.'; end if;
    if v_room.status = 'playing' then return to_jsonb(p_lobby); end if;
    if v_room.status <> 'waiting' then raise exception 'The room has ended.'; end if;
    select count(*) into v_connected from game_private.memberships m
      where m.lobby_id = p_lobby and exists (select 1 from game_private.connections c
        where c.lobby_id = p_lobby and c.user_id = m.user_id and c.expires_at > now());
    if v_connected < game_private.jinx_rule('min_players') then
      raise exception 'At least % connected players are required.', game_private.jinx_rule('min_players');
    end if;
    update game_private.lobbies set status = 'playing' where id = p_lobby;
    perform game_private.jinx_start_match(p_lobby);
    perform game_private.sync_summary(p_lobby);
    return to_jsonb(p_lobby);
  elsif p_event in ('rematch','cancel_rematch') then
    raise exception 'Create a new lobby for another match.';
  elsif p_event = 'leave' then
    if v_room.status = 'playing' and v_m.lobby_id is not null and v_m.phase <> 'finished' then
      perform game_private.jinx_depart(p_lobby, p_actor);
      return 'true'::jsonb;
    end if;
    return null;
  end if;
  -- prune (prune_lobby holds the room lock and syncs the summary afterwards)
  if v_room.status <> 'playing' or v_m.lobby_id is null or v_m.phase = 'finished' then return null; end if;
  delete from game_private.connections where lobby_id = p_lobby and expires_at <= now();
  for v_user in select p.user_id from game_private.jinx_players p where p.lobby_id = p_lobby and p.active
      and not exists (select 1 from game_private.connections c where c.lobby_id = p_lobby and c.user_id = p.user_id)
      order by p.seat loop
    perform game_private.jinx_depart(p_lobby, v_user);
  end loop;
  perform game_private.jinx_tick(p_lobby);
  return 'true'::jsonb;
end;
$function$;

-- dispatch_room_game from 20261215030000_last_shell_rooms plus Don't Jinx Larry.
-- Every existing branch is kept unchanged.
CREATE OR REPLACE FUNCTION game_private.dispatch_room_game (
  p_game     text,
  p_event    text,
  p_lobby    uuid    DEFAULT NULL::uuid,
  p_actor    uuid    DEFAULT NULL::uuid,
  p_round    integer DEFAULT NULL::integer,
  p_legacy   boolean DEFAULT false,
  p_playable boolean DEFAULT false,
  p_snapshot jsonb   DEFAULT NULL::jsonb
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
 case p_game
 when 'tic-tac-toe' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.tic_tac_toe_room_adapter(p_event,p_lobby,p_actor,p_round,p_legacy,p_playable,p_snapshot);
 when 'relay-room' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.relay_room_adapter(p_event,p_lobby,p_actor,p_playable);
 when 'cs-web' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.cs_web_room_adapter(p_event,p_lobby,p_actor,p_playable);
 when 'prop-hunt', 'sniper-duels' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.embedded_game_room_adapter(p_event,p_lobby,p_actor,p_playable);
 when 'last-shell' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.last_shell_room_adapter(p_event,p_lobby,p_actor,p_round,p_playable);
 when 'jinx-larry' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.jinx_larry_room_adapter(p_event,p_lobby,p_actor,p_round,p_playable);
 when 'poker' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.poker_room_adapter(p_event,p_lobby,p_actor,p_round,p_legacy,p_playable,p_snapshot);
 else
  return null;
 end case;
end;
$function$;

CREATE OR REPLACE FUNCTION public.jinx_view (
  p_lobby uuid
)
  RETURNS jsonb
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select game_private.jinx_view(p_lobby);
$function$;

CREATE OR REPLACE FUNCTION public.jinx_action (
  p_lobby    uuid,
  p_revision integer,
  p_action   text,
  p_payload  jsonb DEFAULT NULL::jsonb
)
  RETURNS jsonb
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select game_private.jinx_action(p_lobby, p_revision, p_action, p_payload);
$function$;

-- No browser grants on any table or helper. Only the two entry points are callable.
REVOKE ALL ON game_private.jinx_questions   FROM PUBLIC, anon, authenticated;
REVOKE ALL ON game_private.jinx_answers     FROM PUBLIC, anon, authenticated;
REVOKE ALL ON game_private.jinx_scoring     FROM PUBLIC, anon, authenticated;
REVOKE ALL ON game_private.jinx_rules       FROM PUBLIC, anon, authenticated;
REVOKE ALL ON game_private.jinx_settings    FROM PUBLIC, anon, authenticated;
REVOKE ALL ON game_private.jinx_matches     FROM PUBLIC, anon, authenticated;
REVOKE ALL ON game_private.jinx_players     FROM PUBLIC, anon, authenticated;
REVOKE ALL ON game_private.jinx_submissions FROM PUBLIC, anon, authenticated;
REVOKE ALL ON game_private.jinx_results     FROM PUBLIC, anon, authenticated;

DO $revoke$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where n.nspname = 'game_private' and (p.proname like 'jinx\_%' or p.proname = 'jinx_larry_room_adapter') loop
    execute format('revoke all on function %s from public, anon, authenticated', r.sig);
  end loop;
end;
$revoke$;
REVOKE ALL ON FUNCTION "game_private"."dispatch_room_game"(text, text, uuid, uuid, integer, boolean, boolean, jsonb) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION "game_private"."jinx_view"(uuid) TO "authenticated";
GRANT EXECUTE ON FUNCTION "game_private"."jinx_action"(uuid, integer, text, jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."jinx_view"(uuid) FROM PUBLIC, "anon";
REVOKE ALL ON FUNCTION "public"."jinx_action"(uuid, integer, text, jsonb) FROM PUBLIC, "anon";
GRANT EXECUTE ON FUNCTION "public"."jinx_view"(uuid) TO "authenticated";
GRANT EXECUTE ON FUNCTION "public"."jinx_action"(uuid, integer, text, jsonb) TO "authenticated";
GRANT EXECUTE ON FUNCTION "public"."jinx_view"(uuid) TO "service_role";
GRANT EXECUTE ON FUNCTION "public"."jinx_action"(uuid, integer, text, jsonb) TO "service_role";

NOTIFY pgrst,'reload schema';
COMMIT;
