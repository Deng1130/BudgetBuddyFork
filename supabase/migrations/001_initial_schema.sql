-- a) Create an enum for bill frequency if not exists
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_type
    WHERE typname = 'bill_frequency'
      AND typnamespace = 'public'::regnamespace
  ) THEN
    CREATE TYPE public.bill_frequency AS ENUM (
      'daily', 'weekly', 'biweekly', 'monthly', 'quarterly', 'yearly'
    );
  END IF;
END $$;

-- b) Create an enum for expense categories if not exists
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_type
    WHERE typname = 'expense_category'
      AND typnamespace = 'public'::regnamespace
  ) THEN
    CREATE TYPE public.expense_category AS ENUM (
      'food', 'transport', 'housing', 'utilities', 'entertainment',
      'healthcare', 'education', 'shopping', 'subscriptions', 'other'
    );
  END IF;
END $$;

-- c) Create the profiles table
CREATE TABLE IF NOT EXISTS public.profiles (
  id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  display_name TEXT,
  avatar_url TEXT,
  preferred_currency TEXT DEFAULT 'USD',
  created_at TIMESTAMPTZ DEFAULT NOW()
);

-- d) Create a trigger function that auto-creates a profile row when a new user signs up
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  INSERT INTO public.profiles (id, display_name, avatar_url)
  VALUES (
    NEW.id,
    COALESCE(NEW.raw_user_meta_data->>'full_name', NEW.email),
    NEW.raw_user_meta_data->>'avatar_url'
  )
  ON CONFLICT (id) DO NOTHING;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- Backfill profiles for any auth users that existed before this migration was applied
INSERT INTO public.profiles (id, display_name, avatar_url)
SELECT
  u.id,
  COALESCE(u.raw_user_meta_data->>'full_name', u.email),
  u.raw_user_meta_data->>'avatar_url'
FROM auth.users AS u
ON CONFLICT (id) DO NOTHING;

-- e) Create the expenses table
CREATE TABLE IF NOT EXISTS public.expenses (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  title TEXT NOT NULL,
  amount NUMERIC(12, 2) NOT NULL CHECK (amount > 0),
  category expense_category NOT NULL DEFAULT 'other',
  notes TEXT,
  expense_date DATE NOT NULL DEFAULT CURRENT_DATE,
  created_at TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_expenses_user_date ON public.expenses(user_id, expense_date DESC);

-- f) Create the recurring_bills table
CREATE TABLE IF NOT EXISTS public.recurring_bills (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  title TEXT NOT NULL,
  amount NUMERIC(12, 2) NOT NULL CHECK (amount > 0),
  category expense_category NOT NULL DEFAULT 'subscriptions',
  frequency bill_frequency NOT NULL DEFAULT 'monthly',
  interval_value INT NOT NULL DEFAULT 1 CHECK (interval_value > 0),
  start_date DATE NOT NULL DEFAULT CURRENT_DATE,
  total_repetitions INT CHECK (total_repetitions IS NULL OR total_repetitions > 0),
  -- NULL = infinite recurrence
  repetitions_completed INT NOT NULL DEFAULT 0,
  is_active BOOLEAN NOT NULL DEFAULT TRUE,
  notes TEXT,
  created_at TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_recurring_bills_user ON public.recurring_bills(user_id, is_active);

-- g) Create the recurring_bill_instances table
CREATE TABLE IF NOT EXISTS public.recurring_bill_instances (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  bill_id UUID NOT NULL REFERENCES public.recurring_bills(id) ON DELETE CASCADE,
  user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  due_date DATE NOT NULL,
  amount NUMERIC(12, 2) NOT NULL CHECK (amount > 0),
  is_paid BOOLEAN NOT NULL DEFAULT FALSE,
  paid_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ DEFAULT NOW(),
  CONSTRAINT recurring_bill_instances_bill_due_unique UNIQUE (bill_id, due_date)
);

-- Ensure constraints exist if recurring_bill_instances was created by an earlier schema run
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'recurring_bill_instances_amount_check'
      AND conrelid = 'public.recurring_bill_instances'::regclass
  ) THEN
    ALTER TABLE public.recurring_bill_instances
      ADD CONSTRAINT recurring_bill_instances_amount_check CHECK (amount > 0);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'recurring_bill_instances_bill_due_unique'
      AND conrelid = 'public.recurring_bill_instances'::regclass
  ) THEN
    ALTER TABLE public.recurring_bill_instances
      ADD CONSTRAINT recurring_bill_instances_bill_due_unique UNIQUE (bill_id, due_date);
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_bill_instances_user_date
  ON public.recurring_bill_instances(user_id, due_date DESC);
CREATE INDEX IF NOT EXISTS idx_bill_instances_bill
  ON public.recurring_bill_instances(bill_id);

-- h) Enable Row Level Security (RLS) on ALL tables and create strict policies

-- PROFILES
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view own profiles" ON public.profiles;
CREATE POLICY "Users can view own profiles" ON public.profiles
  FOR SELECT USING (auth.uid() = id);

DROP POLICY IF EXISTS "Users can insert own profiles" ON public.profiles;
CREATE POLICY "Users can insert own profiles" ON public.profiles
  FOR INSERT WITH CHECK (auth.uid() = id);

DROP POLICY IF EXISTS "Users can update own profiles" ON public.profiles;
CREATE POLICY "Users can update own profiles" ON public.profiles
  FOR UPDATE USING (auth.uid() = id)
  WITH CHECK (auth.uid() = id);

DROP POLICY IF EXISTS "Users can delete own profiles" ON public.profiles;
CREATE POLICY "Users can delete own profiles" ON public.profiles
  FOR DELETE USING (auth.uid() = id);

-- EXPENSES
ALTER TABLE public.expenses ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view own expenses" ON public.expenses;
CREATE POLICY "Users can view own expenses" ON public.expenses
  FOR SELECT USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can insert own expenses" ON public.expenses;
CREATE POLICY "Users can insert own expenses" ON public.expenses
  FOR INSERT WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update own expenses" ON public.expenses;
CREATE POLICY "Users can update own expenses" ON public.expenses
  FOR UPDATE USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can delete own expenses" ON public.expenses;
CREATE POLICY "Users can delete own expenses" ON public.expenses
  FOR DELETE USING (auth.uid() = user_id);

-- RECURRING BILLS
ALTER TABLE public.recurring_bills ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view own recurring_bills" ON public.recurring_bills;
CREATE POLICY "Users can view own recurring_bills" ON public.recurring_bills
  FOR SELECT USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can insert own recurring_bills" ON public.recurring_bills;
CREATE POLICY "Users can insert own recurring_bills" ON public.recurring_bills
  FOR INSERT WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update own recurring_bills" ON public.recurring_bills;
CREATE POLICY "Users can update own recurring_bills" ON public.recurring_bills
  FOR UPDATE USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can delete own recurring_bills" ON public.recurring_bills;
CREATE POLICY "Users can delete own recurring_bills" ON public.recurring_bills
  FOR DELETE USING (auth.uid() = user_id);

-- RECURRING BILL INSTANCES
ALTER TABLE public.recurring_bill_instances ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view own recurring_bill_instances" ON public.recurring_bill_instances;
CREATE POLICY "Users can view own recurring_bill_instances" ON public.recurring_bill_instances
  FOR SELECT USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can insert own recurring_bill_instances" ON public.recurring_bill_instances;
CREATE POLICY "Users can insert own recurring_bill_instances" ON public.recurring_bill_instances
  FOR INSERT WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update own recurring_bill_instances" ON public.recurring_bill_instances;
CREATE POLICY "Users can update own recurring_bill_instances" ON public.recurring_bill_instances
  FOR UPDATE USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can delete own recurring_bill_instances" ON public.recurring_bill_instances;
CREATE POLICY "Users can delete own recurring_bill_instances" ON public.recurring_bill_instances
  FOR DELETE USING (auth.uid() = user_id);

-- i) Create a database function to generate upcoming bill instances
CREATE OR REPLACE FUNCTION public.generate_bill_instances(p_bill_id UUID, p_count INT DEFAULT 6)
RETURNS SETOF public.recurring_bill_instances
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_bill public.recurring_bills%ROWTYPE;
  v_due_date DATE;
  v_instances_generated INT := 0;
  v_interval_str TEXT;
BEGIN
  -- Get the bill details
  SELECT * INTO v_bill FROM public.recurring_bills WHERE id = p_bill_id;

  IF NOT FOUND OR NOT v_bill.is_active THEN
    RETURN;
  END IF;

  -- Enforce ownership unless invoked with service_role
  IF COALESCE(auth.role(), '') <> 'service_role'
     AND v_bill.user_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Unauthorized to generate instances for this bill'
      USING ERRCODE = '42501';
  END IF;

  -- Determine the postgres interval string based on frequency
  CASE v_bill.frequency
    WHEN 'daily' THEN v_interval_str := v_bill.interval_value || ' days';
    WHEN 'weekly' THEN v_interval_str := v_bill.interval_value || ' weeks';
    WHEN 'biweekly' THEN v_interval_str := (v_bill.interval_value * 2) || ' weeks';
    WHEN 'monthly' THEN v_interval_str := v_bill.interval_value || ' months';
    WHEN 'quarterly' THEN v_interval_str := (v_bill.interval_value * 3) || ' months';
    WHEN 'yearly' THEN v_interval_str := v_bill.interval_value || ' years';
  END CASE;

  -- Generate instances directly from start_date to prevent month-end clamping drift
  WHILE v_instances_generated < p_count LOOP
    -- Stop if we hit the total repetitions limit
    IF v_bill.total_repetitions IS NOT NULL
       AND (v_bill.repetitions_completed + v_instances_generated) >= v_bill.total_repetitions THEN
      EXIT;
    END IF;

    v_due_date := (
      v_bill.start_date
      + (v_interval_str::interval * (v_bill.repetitions_completed + v_instances_generated))
    )::date;

    -- Insert the instance if it doesn't already exist for this exact date and bill
    IF NOT EXISTS (
      SELECT 1 FROM public.recurring_bill_instances
      WHERE bill_id = v_bill.id AND due_date = v_due_date
    ) THEN
      RETURN QUERY INSERT INTO public.recurring_bill_instances (
        bill_id, user_id, due_date, amount
      ) VALUES (
        v_bill.id, v_bill.user_id, v_due_date, v_bill.amount
      ) RETURNING *;
    END IF;

    v_instances_generated := v_instances_generated + 1;
  END LOOP;
END;
$$;

-- j) Grant schema, table, sequence, and function privileges to Supabase API roles
--    (Required when Data API auto-grants or default privileges are not enabled)
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;

GRANT SELECT, INSERT, UPDATE, DELETE
  ON TABLE public.profiles,
           public.expenses,
           public.recurring_bills,
           public.recurring_bill_instances
  TO authenticated;

GRANT ALL
  ON TABLE public.profiles,
           public.expenses,
           public.recurring_bills,
           public.recurring_bill_instances
  TO service_role;

GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.generate_bill_instances(UUID, INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.generate_bill_instances(UUID, INT) TO authenticated, service_role;

ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT ALL ON TABLES TO service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO authenticated, service_role;
