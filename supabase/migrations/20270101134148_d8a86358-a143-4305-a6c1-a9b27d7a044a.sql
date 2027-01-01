ALTER TABLE public.job_subscriptions ADD COLUMN IF NOT EXISTS coupon_applied text, ADD COLUMN IF NOT EXISTS discount_amount integer NOT NULL DEFAULT 0;

CREATE OR REPLACE FUNCTION public.get_coupon_discount(p_code text, p_product text, p_base_amount integer, p_user_id uuid) RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_coupon public.coupons%ROWTYPE; v_discount integer;
BEGIN
 IF p_user_id IS NULL OR auth.uid() IS DISTINCT FROM p_user_id THEN RAISE EXCEPTION 'Please sign in first.'; END IF;
 IF p_code IS NULL OR length(trim(p_code))=0 THEN RETURN 0; END IF;
 IF p_base_amount<0 OR p_product NOT IN ('courses','job_subscription','live_project_subscription') THEN RAISE EXCEPTION 'Invalid order.'; END IF;
 SELECT * INTO v_coupon FROM public.coupons WHERE lower(coupon_code)=lower(trim(p_code)) FOR UPDATE;
 IF NOT FOUND OR coalesce(v_coupon.is_active,false) IS NOT TRUE THEN RAISE EXCEPTION 'This code is not applicable.'; END IF;
 IF v_coupon.valid_from IS NOT NULL AND now()<v_coupon.valid_from THEN RAISE EXCEPTION 'This code is not applicable.'; END IF;
 IF v_coupon.valid_until IS NOT NULL AND now()>v_coupon.valid_until THEN RAISE EXCEPTION 'This code is not applicable.'; END IF;
 IF v_coupon.max_uses IS NOT NULL AND coalesce(v_coupon.current_uses,0)>=v_coupon.max_uses THEN RAISE EXCEPTION 'This code is not applicable.'; END IF;
 IF p_product='live_project_subscription' THEN
   IF NOT EXISTS(SELECT 1 FROM public.lp_coupon_allowlist a WHERE upper(a.coupon_code)=upper(v_coupon.coupon_code)) OR (v_coupon.applies_to IS NOT NULL AND lower(v_coupon.applies_to)<>'live_project_subscription') THEN RAISE EXCEPTION 'This code is not applicable to this plan.'; END IF;
 ELSIF p_product='job_subscription' THEN
   IF v_coupon.applies_to IS NOT NULL AND lower(v_coupon.applies_to)<>'job_subscription' THEN RAISE EXCEPTION 'This code is not applicable.'; END IF;
 ELSE
   IF v_coupon.applies_to IS NOT NULL AND lower(v_coupon.applies_to) NOT IN ('course','courses','group_enrollment') THEN RAISE EXCEPTION 'This code is not applicable.'; END IF;
 END IF;
 IF coalesce(v_coupon.is_reusable,true)=false THEN
   IF p_product='job_subscription' AND EXISTS(SELECT 1 FROM public.job_subscriptions s WHERE s.user_id=p_user_id AND upper(s.coupon_applied)=upper(v_coupon.coupon_code)) THEN RAISE EXCEPTION 'This code is not applicable.'; END IF;
   IF p_product='live_project_subscription' AND EXISTS(SELECT 1 FROM public.live_project_subscriptions s WHERE s.user_id=p_user_id AND upper(s.coupon_applied)=upper(v_coupon.coupon_code)) THEN RAISE EXCEPTION 'This code is not applicable.'; END IF;
   IF p_product='courses' AND EXISTS(SELECT 1 FROM public.orders o WHERE o.user_id=p_user_id AND upper(o.coupon_applied)=upper(v_coupon.coupon_code)) THEN RAISE EXCEPTION 'This code is not applicable.'; END IF;
 END IF;
 v_discount:=round((p_base_amount::numeric*coalesce(v_coupon.discount_percent,0)/100.0)+(coalesce(v_coupon.discount_amount,0)*100))::integer;
 RETURN least(greatest(v_discount,0),p_base_amount);
END; $$;

CREATE OR REPLACE FUNCTION public.validate_coupon_for_product(input_code text, product text) RETURNS TABLE(is_valid boolean,discount_percent numeric,discount_amount numeric,discount_type text,error_message text) LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE v_coupon public.coupons%ROWTYPE; v_base integer;
BEGIN
 IF auth.uid() IS NULL THEN RETURN QUERY SELECT false,0::numeric,0::numeric,''::text,'Please sign in to use a code.'::text; RETURN; END IF;
 IF input_code IS NULL OR length(trim(input_code))=0 OR product NOT IN ('courses','job_subscription','live_project_subscription') THEN RETURN QUERY SELECT false,0::numeric,0::numeric,''::text,'This code is not applicable.'::text; RETURN; END IF;
 SELECT * INTO v_coupon FROM public.coupons c WHERE lower(c.coupon_code)=lower(trim(input_code));
 IF NOT FOUND THEN RETURN QUERY SELECT false,0::numeric,0::numeric,''::text,'This code is not applicable.'::text; RETURN; END IF;
 IF product='live_project_subscription' AND NOT EXISTS(SELECT 1 FROM public.lp_coupon_allowlist a WHERE upper(a.coupon_code)=upper(v_coupon.coupon_code)) THEN RETURN QUERY SELECT false,0::numeric,0::numeric,''::text,'This code is not applicable to this plan.'::text; RETURN; END IF;
 v_base:=CASE WHEN product='job_subscription' THEN 29900 ELSE 100000 END;
 BEGIN PERFORM public.get_coupon_discount(input_code,product,v_base,auth.uid()); EXCEPTION WHEN OTHERS THEN RETURN QUERY SELECT false,0::numeric,0::numeric,''::text,CASE WHEN product='live_project_subscription' THEN 'This code is not applicable to this plan.' ELSE 'This code is not applicable.' END::text; RETURN; END;
 RETURN QUERY SELECT true,coalesce(v_coupon.discount_percent,0),coalesce(v_coupon.discount_amount,0),coalesce(v_coupon.discount_type,'percentage'),NULL::text;
END; $$;

CREATE OR REPLACE FUNCTION public.guard_course_order() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE v_price integer; v_discount integer; v_code text;
BEGIN
 IF TG_OP='INSERT' THEN
   IF auth.uid() IS DISTINCT FROM NEW.user_id AND NOT public.is_admin(auth.uid()) THEN RAISE EXCEPTION 'Order owner does not match signed-in user.'; END IF;
   SELECT price INTO v_price FROM public.courses WHERE id=NEW.course_id AND is_active=true;
   IF NOT FOUND THEN RAISE EXCEPTION 'This course is not available.'; END IF;
   v_code:=nullif(upper(trim(coalesce(NEW.coupon_applied,''))),'');
   IF v_code IS NULL THEN v_discount:=0; NEW.coupon_applied:=NULL; ELSE v_discount:=public.get_coupon_discount(v_code,'courses',v_price,NEW.user_id); UPDATE public.coupons SET current_uses=coalesce(current_uses,0)+1 WHERE upper(coupon_code)=v_code; NEW.coupon_applied:=v_code; END IF;
   NEW.discount_amount:=v_discount; NEW.amount:=v_price-v_discount; NEW.status:='pending'; NEW.invoice_number:=NULL; NEW.invoice_generated_at:=NULL; NEW.completed_at:=NULL;
 ELSIF TG_OP='UPDATE' THEN
   IF NOT public.is_admin(auth.uid()) THEN RAISE EXCEPTION 'Only administrators can change an order.'; END IF;
   NEW.user_id:=OLD.user_id; NEW.course_id:=OLD.course_id; NEW.order_id:=OLD.order_id; NEW.amount:=OLD.amount; NEW.coupon_applied:=OLD.coupon_applied; NEW.discount_amount:=OLD.discount_amount; NEW.student_name:=OLD.student_name; NEW.student_email:=OLD.student_email; NEW.student_phone:=OLD.student_phone; NEW.group_enrollment_id:=OLD.group_enrollment_id;
 END IF;
 RETURN NEW;
END; $$;
DROP TRIGGER IF EXISTS guard_course_order_trigger ON public.orders;
CREATE TRIGGER guard_course_order_trigger BEFORE INSERT OR UPDATE ON public.orders FOR EACH ROW EXECUTE FUNCTION public.guard_course_order();

CREATE OR REPLACE FUNCTION public.validate_job_subscription() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE v_discount integer; v_code text;
BEGIN
 IF TG_OP='INSERT' THEN
   IF auth.uid() IS DISTINCT FROM NEW.user_id THEN RAISE EXCEPTION 'Subscription owner does not match signed-in user.'; END IF;
   IF NEW.order_id IS NULL OR length(trim(NEW.order_id))<8 OR length(trim(NEW.order_id))>32 OR NEW.order_id !~ '^[A-Za-z0-9]+$' THEN RAISE EXCEPTION 'Invalid UPI transaction ID. Must be 8–32 alphanumeric characters.'; END IF;
   v_code:=nullif(upper(trim(coalesce(NEW.coupon_applied,''))),'');
   IF v_code IS NULL THEN v_discount:=0; NEW.coupon_applied:=NULL; ELSE v_discount:=public.get_coupon_discount(v_code,'job_subscription',29900,NEW.user_id); UPDATE public.coupons SET current_uses=coalesce(current_uses,0)+1 WHERE upper(coupon_code)=v_code; NEW.coupon_applied:=v_code; END IF;
   NEW.discount_amount:=v_discount; NEW.amount:=(29900-v_discount)/100;
   IF NEW.amount<=0 THEN RAISE EXCEPTION 'This code is not applicable.'; END IF;
   NEW.payment_status:='pending'; NEW.status:='pending_verification'; NEW.starts_at:=now(); NEW.expires_at:=now()+interval '3 months';
 ELSE
   IF NOT public.is_admin(auth.uid()) THEN RAISE EXCEPTION 'Only administrators can verify payment.'; END IF;
   IF NEW.status='active' AND OLD.status<>'active' THEN NEW.payment_status:='completed'; NEW.starts_at:=now(); NEW.expires_at:=now()+interval '3 months'; ELSIF NEW.status IN ('rejected','blocked') THEN NEW.payment_status:='failed'; END IF;
   NEW.user_id:=OLD.user_id; NEW.order_id:=OLD.order_id; NEW.amount:=OLD.amount; NEW.coupon_applied:=OLD.coupon_applied; NEW.discount_amount:=OLD.discount_amount;
 END IF;
 RETURN NEW;
END; $$;

CREATE OR REPLACE FUNCTION public.guard_quiz_attempt_insert() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
 IF auth.uid() IS DISTINCT FROM NEW.user_id THEN RAISE EXCEPTION 'Quiz attempt owner does not match signed-in user.'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.quizzes q WHERE q.id=NEW.quiz_id AND q.is_active=true AND (q.course_id IS NULL OR EXISTS(SELECT 1 FROM public.courses c WHERE c.id=q.course_id AND c.is_active=true))) THEN RAISE EXCEPTION 'This quiz is not available.'; END IF;
 NEW.started_at:=now(); NEW.completed_at:=NULL; NEW.score:=NULL; NEW.total_points:=NULL; NEW.passed:=NULL; NEW.answers:=NULL; RETURN NEW;
END; $$;
DROP TRIGGER IF EXISTS guard_quiz_attempt_insert_trigger ON public.quiz_attempts;
CREATE TRIGGER guard_quiz_attempt_insert_trigger BEFORE INSERT ON public.quiz_attempts FOR EACH ROW EXECUTE FUNCTION public.guard_quiz_attempt_insert();

CREATE OR REPLACE FUNCTION public.get_quiz_questions(p_quiz_id uuid) RETURNS TABLE(id uuid,quiz_id uuid,question_text text,options jsonb,points integer,order_index integer) LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public AS $$
 SELECT q.id,q.quiz_id,q.question_text,q.options,coalesce(q.points,0),coalesce(q.order_index,0) FROM public.quiz_questions q JOIN public.quizzes z ON z.id=q.quiz_id WHERE q.quiz_id=p_quiz_id AND z.is_active=true AND (z.course_id IS NULL OR EXISTS(SELECT 1 FROM public.courses c WHERE c.id=z.course_id AND c.is_active=true)) ORDER BY q.order_index;
$$;
CREATE OR REPLACE FUNCTION public.submit_quiz_attempt(p_attempt_id uuid,p_answers jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE v_attempt public.quiz_attempts%ROWTYPE; v_quiz public.quizzes%ROWTYPE; v_question record; v_selected text; v_correct boolean; v_score integer:=0; v_total integer:=0; v_details jsonb:='[]'::jsonb;
BEGIN
 IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Please sign in to save this quiz.'; END IF;
 IF jsonb_typeof(p_answers)<>'array' OR jsonb_array_length(p_answers)>200 THEN RAISE EXCEPTION 'Invalid quiz answers.'; END IF;
 SELECT * INTO v_attempt FROM public.quiz_attempts WHERE id=p_attempt_id AND user_id=auth.uid() FOR UPDATE;
 IF NOT FOUND OR v_attempt.completed_at IS NOT NULL THEN RAISE EXCEPTION 'This quiz attempt is unavailable or already submitted.'; END IF;
 SELECT * INTO v_quiz FROM public.quizzes WHERE id=v_attempt.quiz_id AND is_active=true;
 IF NOT FOUND THEN RAISE EXCEPTION 'This quiz is no longer available.'; END IF;
 FOR v_question IN SELECT q.id,q.correct_option_id,coalesce(q.points,0) AS points,q.options FROM public.quiz_questions q WHERE q.quiz_id=v_attempt.quiz_id ORDER BY q.order_index LOOP
   SELECT a->>'selected_option_id' INTO v_selected FROM jsonb_array_elements(p_answers) a WHERE a->>'question_id'=v_question.id::text LIMIT 1;
   IF v_selected IS NOT NULL AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(v_question.options) opt WHERE opt->>'id'=v_selected) THEN RAISE EXCEPTION 'Invalid answer option.'; END IF;
   v_correct:=coalesce(v_selected=v_question.correct_option_id,false); v_total:=v_total+v_question.points; IF v_correct THEN v_score:=v_score+v_question.points; END IF;
   v_details:=v_details||jsonb_build_array(jsonb_build_object('question_id',v_question.id,'selected_option_id',coalesce(v_selected,''),'is_correct',v_correct,'correct_option_id',v_question.correct_option_id));
 END LOOP;
 UPDATE public.quiz_attempts SET completed_at=now(),score=v_score,total_points=v_total,passed=(v_total>0 AND round(v_score::numeric*100/v_total)>=v_quiz.passing_score),answers=v_details WHERE id=p_attempt_id;
 RETURN jsonb_build_object('score',v_score,'total_points',v_total,'passed',(v_total>0 AND round(v_score::numeric*100/v_total)>=v_quiz.passing_score),'answers',v_details);
END; $$;

CREATE OR REPLACE FUNCTION public.guard_teammate_join_request() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
 IF TG_OP='INSERT' THEN IF auth.uid() IS DISTINCT FROM NEW.requester_user_id THEN RAISE EXCEPTION 'Request owner does not match signed-in user.'; END IF; NEW.status:='pending';
 ELSE
   IF NOT EXISTS(SELECT 1 FROM public.live_project_teammate_profiles p WHERE p.id=OLD.profile_id AND p.user_id=auth.uid()) THEN RAISE EXCEPTION 'Only the profile owner can respond.'; END IF;
   IF NEW.status NOT IN ('accepted','rejected','pending') THEN RAISE EXCEPTION 'Invalid request status.'; END IF;
   NEW.id:=OLD.id; NEW.profile_id:=OLD.profile_id; NEW.requester_user_id:=OLD.requester_user_id; NEW.requester_name:=OLD.requester_name; NEW.requester_email:=OLD.requester_email; NEW.requester_phone:=OLD.requester_phone; NEW.message:=OLD.message; NEW.created_at:=OLD.created_at;
 END IF; RETURN NEW;
END; $$;
DROP TRIGGER IF EXISTS guard_teammate_join_request_trigger ON public.teammate_join_requests;
CREATE TRIGGER guard_teammate_join_request_trigger BEFORE INSERT OR UPDATE ON public.teammate_join_requests FOR EACH ROW EXECUTE FUNCTION public.guard_teammate_join_request();
CREATE OR REPLACE FUNCTION public.list_teammate_profiles() RETURNS TABLE(id uuid,user_id uuid,display_name text,headline text,about text,course_id uuid,course_title text,preferred_domain text,skills text[],experience_level text,city text,availability text,linkedin_url text,status text,views_count integer,join_requests_count integer,created_at timestamptz) LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public AS $$
 SELECT p.id,p.user_id,p.display_name,p.headline,p.about,p.course_id,c.title,p.preferred_domain,p.skills,p.experience_level,p.city,p.availability,p.linkedin_url,p.status,p.views_count,p.join_requests_count,p.created_at FROM public.live_project_teammate_profiles p LEFT JOIN public.courses c ON c.id=p.course_id WHERE auth.uid() IS NOT NULL AND (p.status='open' OR p.user_id=auth.uid()) ORDER BY p.created_at DESC LIMIT 200;
$$;

CREATE OR REPLACE FUNCTION public.guard_inquiry_write() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
 IF TG_OP='INSERT' THEN
   IF length(trim(NEW.name))<2 OR length(trim(NEW.name))>80 OR NEW.email !~* '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$' OR NEW.message IS NULL OR length(trim(NEW.message))<20 OR length(NEW.message)>1000 THEN RAISE EXCEPTION 'Please check the inquiry details.'; END IF;
   NEW.created_at:=now(); NEW.status:='new'; NEW.email:=lower(trim(NEW.email));
 ELSE NEW.name:=OLD.name; NEW.email:=OLD.email; NEW.phone:=OLD.phone; NEW.message:=OLD.message; NEW.course_interest:=OLD.course_interest; NEW.created_at:=OLD.created_at; END IF; RETURN NEW;
END; $$;
DROP TRIGGER IF EXISTS guard_inquiry_write_trigger ON public.inquiries;
CREATE TRIGGER guard_inquiry_write_trigger BEFORE INSERT OR UPDATE ON public.inquiries FOR EACH ROW EXECUTE FUNCTION public.guard_inquiry_write();

CREATE OR REPLACE FUNCTION public.has_live_project_access(_user_id uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public AS $$
 SELECT _user_id IS NOT NULL AND _user_id=auth.uid() AND EXISTS(SELECT 1 FROM public.live_project_code_unlocks u JOIN public.live_project_access_codes c ON c.user_id=u.user_id AND upper(c.code)=upper(u.code) JOIN public.live_project_subscriptions s ON s.id=c.subscription_id AND s.user_id=c.user_id WHERE u.user_id=_user_id AND (s.status IN ('pending_review','awaiting_payment') OR (s.status='active' AND s.expires_at>now())));
$$;
CREATE OR REPLACE FUNCTION public.is_admin(user_uuid uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public AS $$ SELECT user_uuid IS NOT NULL AND user_uuid=auth.uid() AND EXISTS(SELECT 1 FROM public.admin_users a WHERE a.user_id=user_uuid); $$;

ALTER POLICY "Admin users can delete referral codes" ON public."Referral" TO authenticated;
ALTER POLICY "Admin users can insert referral codes" ON public."Referral" TO authenticated;
ALTER POLICY "Admin users can update referral codes" ON public."Referral" TO authenticated;
ALTER POLICY "Admin users can view all referral codes" ON public."Referral" TO authenticated;
ALTER POLICY "Admin users can delete customers" ON public.customers TO authenticated;
ALTER POLICY "Admin users can insert customers" ON public.customers TO authenticated;
ALTER POLICY "Admin users can update customers" ON public.customers TO authenticated;
ALTER POLICY "Admin users can view all customers" ON public.customers TO authenticated;
ALTER POLICY "Admin can update inquiries" ON public.inquiries TO authenticated;
ALTER POLICY "Admin can view all inquiries" ON public.inquiries TO authenticated;
ALTER POLICY "Admin can manage all applications" ON public.job_applications TO authenticated;
ALTER POLICY "Admins can view broadcast state" ON public.job_broadcast_state TO authenticated;
ALTER POLICY "Admin can manage all job postings" ON public.job_postings TO authenticated;
ALTER POLICY "Admin can update all job postings" ON public.job_postings TO authenticated;
ALTER POLICY "Admin can manage all coupon usage" ON public.job_subscription_coupon_usage TO authenticated;
ALTER POLICY "Admin can manage all subscriptions" ON public.job_subscriptions TO authenticated;
ALTER POLICY "Admin can update orders" ON public.orders TO authenticated;
ALTER POLICY "Users can view their own orders or admin can view all" ON public.orders TO authenticated;
ALTER POLICY "Admin can manage quizzes" ON public.quizzes TO authenticated;
ALTER POLICY "Admin can manage all recruiters" ON public.recruiters TO authenticated;
ALTER POLICY "Admin can update all recruiters" ON public.recruiters TO authenticated;
ALTER POLICY "Admin can view all recruiters" ON public.recruiters TO authenticated;
ALTER POLICY "Admin can view all usage" ON public.toolkit_usage TO authenticated;

DROP POLICY IF EXISTS "Authenticated users can view questions" ON public.quiz_questions;
DROP POLICY IF EXISTS "Admin can manage questions" ON public.quiz_questions;
REVOKE ALL ON public.quiz_questions FROM anon,authenticated;
GRANT ALL ON public.quiz_questions TO service_role;
DROP POLICY IF EXISTS "Signed-in users can read interview questions" ON public.course_interview_questions;
CREATE POLICY "Members can read interview questions for active courses" ON public.course_interview_questions FOR SELECT TO authenticated USING (public.is_admin(auth.uid()) OR EXISTS(SELECT 1 FROM public.courses c WHERE c.id=course_interview_questions.course_id AND c.is_active=true));
DROP POLICY IF EXISTS "Signed-in users can read case studies" ON public.course_case_studies;
CREATE POLICY "Members can read case studies for active courses" ON public.course_case_studies FOR SELECT TO authenticated USING (public.is_admin(auth.uid()) OR EXISTS(SELECT 1 FROM public.courses c WHERE c.id=course_case_studies.course_id AND c.is_active=true));
DROP POLICY IF EXISTS "Users can create their own attempts" ON public.quiz_attempts;
DROP POLICY IF EXISTS "Users can update their own attempts" ON public.quiz_attempts;
DROP POLICY IF EXISTS "Users can view their own attempts" ON public.quiz_attempts;
DROP POLICY IF EXISTS "Admin can view all attempts" ON public.quiz_attempts;
CREATE POLICY "Members create attempts for active quizzes" ON public.quiz_attempts FOR INSERT TO authenticated WITH CHECK(auth.uid()=user_id AND EXISTS(SELECT 1 FROM public.quizzes q WHERE q.id=quiz_id AND q.is_active=true));
CREATE POLICY "Members read their quiz attempts" ON public.quiz_attempts FOR SELECT TO authenticated USING(auth.uid()=user_id OR public.is_admin(auth.uid()));
REVOKE UPDATE ON public.quiz_attempts FROM authenticated,anon;
GRANT EXECUTE ON FUNCTION public.get_quiz_questions(uuid) TO anon,authenticated;
GRANT EXECUTE ON FUNCTION public.submit_quiz_attempt(uuid,jsonb) TO authenticated;

DROP POLICY IF EXISTS "Signed-in users can view open teammate profiles" ON public.live_project_teammate_profiles;
CREATE POLICY "Members and admins can view owned teammate profiles" ON public.live_project_teammate_profiles FOR SELECT TO authenticated USING(user_id=auth.uid() OR public.is_admin(auth.uid()));
GRANT EXECUTE ON FUNCTION public.list_teammate_profiles() TO authenticated;
DROP POLICY IF EXISTS "Profile owner can update join request status" ON public.teammate_join_requests;
CREATE POLICY "Profile owners can respond to join requests" ON public.teammate_join_requests FOR UPDATE TO authenticated USING(EXISTS(SELECT 1 FROM public.live_project_teammate_profiles p WHERE p.id=teammate_join_requests.profile_id AND p.user_id=auth.uid())) WITH CHECK(status IN ('pending','accepted','rejected') AND EXISTS(SELECT 1 FROM public.live_project_teammate_profiles p WHERE p.id=teammate_join_requests.profile_id AND p.user_id=auth.uid()));
DROP POLICY IF EXISTS "Anyone can create inquiries" ON public.inquiries;
CREATE POLICY "Public can submit validated inquiries" ON public.inquiries FOR INSERT TO anon,authenticated WITH CHECK(length(trim(name)) BETWEEN 2 AND 80 AND email ~* '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$' AND message IS NOT NULL AND length(trim(message)) BETWEEN 20 AND 1000);
DROP POLICY IF EXISTS "Users can create orders" ON public.orders;
DROP POLICY IF EXISTS "Users can update their own orders" ON public.orders;
CREATE POLICY "Users can create their own course orders" ON public.orders FOR INSERT TO authenticated WITH CHECK(auth.uid()=user_id);
REVOKE UPDATE ON public.orders FROM anon,authenticated;
DROP POLICY IF EXISTS "Users can create their own subscriptions" ON public.job_subscriptions;
CREATE POLICY "Users can submit pending subscription verification" ON public.job_subscriptions FOR INSERT TO authenticated WITH CHECK(auth.uid()=user_id AND payment_status='pending' AND status='pending_verification');
REVOKE UPDATE ON public.job_subscriptions FROM anon,authenticated;
REVOKE ALL ON public.lp_coupon_allowlist FROM anon,authenticated;
DROP POLICY IF EXISTS "Signed-in users can view allowed Live Projects coupons" ON public.lp_coupon_allowlist;
REVOKE ALL ON public.coupons FROM anon,authenticated;
GRANT EXECUTE ON FUNCTION public.validate_coupon_for_product(text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.validate_coupon(text) FROM public,anon,authenticated;
REVOKE ALL ON FUNCTION public.validate_job_subscription() FROM public,anon,authenticated;
REVOKE ALL ON FUNCTION public.has_live_project_access(uuid) FROM public,anon;
GRANT EXECUTE ON FUNCTION public.has_live_project_access(uuid) TO authenticated,service_role;
REVOKE ALL ON FUNCTION public.is_admin(uuid) FROM public,anon;
GRANT EXECUTE ON FUNCTION public.is_admin(uuid) TO authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_coupon_discount(text,text,integer,uuid) TO authenticated,service_role;
