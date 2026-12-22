CREATE TABLE public.trace_test_v2 (
    singleton boolean PRIMARY KEY CHECK (singleton),
    marker text NOT NULL CHECK (marker = 'synthetic migration v2')
);
INSERT INTO public.trace_test_v2(singleton, marker) VALUES (true, 'synthetic migration v2');
