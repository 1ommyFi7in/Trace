CREATE TABLE public.trace_test_v4 (
    singleton boolean PRIMARY KEY CHECK (singleton),
    marker text NOT NULL CHECK (marker = 'synthetic migration v4')
);
INSERT INTO public.trace_test_v4(singleton, marker) VALUES (true, 'synthetic migration v4');
