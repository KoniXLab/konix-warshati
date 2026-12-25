# KoniX Warshati — مكتبة المكونات

القاعدة: أي نمط عرض يتكرر في شاشتين أو أكثر يصبح component واحدًا هنا،
والواجهات تركّب منه ولا تعيد رسمه. الهوية كحلية/ذهبية، وكل الأنماط
تستعمل خصائص منطقية (inline-start/end) فتعمل RTL وLTR بلا نسختين.

## حصر الأنماط المتكررة وتحويلها

| النمط المتكرر | أين يتكرر | الـ component |
| --- | --- | --- |
| زر إجراء كبير ملوّن | لوحة التحكم ×4، إجراءات سريعة | `BigActionButton` |
| بطاقة رقم بعنوان وقيمة ذهبية | لوحة التحكم، التقارير، ملفات | `StatCard` |
| سطر عنوان/قيمة | كشف عامل، فاتورة، ملف زبون، لوحة | `InfoRow` |
| مبلغ بالدينار | كل الشاشات المالية | `Money` |
| شارة حالة ملوّنة مع نص | إصلاحات، مواعيد، عمال، فواتير، مخزون | `StatusBadge` / `Badge` |
| صف سيارة بوقت وحالة وأزرار | قائمة اليوم، المواعيد، الحالية | `JobRow` |
| بطاقة إصلاح بعماله وتقدمه | الحالية، تنتظر قطعة، جاهزة | `RepairCard` |
| أسماء عمال كرقائق / اختيار منفذين | بطاقة إصلاح، بدء إصلاح، ملف عامل | `WorkerChips` |
| جدول بعناوين وصفوف | مخزون، عمال، دفعات، فواتير، تدقيق | `DataTable` |
| حقل بعنوان وتلميح وخطأ | كل النماذج | `Field` + `TextField`/`NumberField`/`DateField`/`TimeField`/`SelectField`/`TextAreaField` |
| بحث برقم التسجيل/الهاتف | الشريط العلوي، كل القوائم | `SearchInput` |
| مفتاح تشغيل/إيقاف | الإعدادات، TVA، القفل | `Switch` |
| اختيار من خيارين/ثلاثة | TVA، اللغة، الفترة | `SegmentedControl` |
| تبويبات ملف | زبون، سيارة، عامل | `Tabs` |
| هيكل تطبيق: تنقل + شريط علوي | كل الشاشات | `AppShell` |
| عنوان صفحة وأزراره | كل الشاشات | `PageHeader` / `SectionTitle` |
| نافذة نموذج | إنشاء موعد/إصلاح/دفعة… | `Modal` |
| تأكيد قبل فعل لا يُعكس | اعتماد فاتورة، إغلاق شهر، حذف | `ConfirmDialog` |
| تحذير القاعدة ثم تأكيد | بيع بالسالب، تداخل موعد | `WarningConfirmDialog` |
| تنبيه نجاح/خطأ عابر | بعد كل إجراء | `ToastProvider` / `useToast` |
| شريط تنبيهات | لوحة التحكم، مخزون سالب | `AlertBanner` |
| حالة فارغة بزر إجراء | قوائم خالية | `EmptyState` |
| شريط تقدم | إصلاح جارٍ، نسخ احتياطي | `ProgressBar` |
| شريط أسبوع | تقويم المواعيد | `WeekStrip` |
| كشف عامل شهري | ملف العامل، لوحة | `WorkerStatementCard` |
| ورقة فاتورة للمعاينة/الطباعة | فواتير، تسليم | `InvoicePaper` |
| أزرار بأنواع وأحجام | كل مكان | `Button` / `IconButton` |
| بطاقة عامة بعنوان | كل مكان | `Card` |

## الملفات
- `src/styles/components.css` — رموز التصميم وكل الأنماط
- `src/components/primitives.tsx` — أزرار، بطاقات، شارات، نقود، رقائق عمال
- `src/components/forms.tsx` — حقول، بحث، مفتاح، اختيار مجزأ
- `src/components/layout.tsx` — هيكل، تبويبات، نوافذ، تأكيد، تنبيهات عابرة
- `src/components/data.tsx` — جدول، شريط أسبوع
- `src/components/domain.tsx` — صف/بطاقة إصلاح، كشف عامل، ورقة فاتورة
- `src/showcase/Showcase.tsx` — معرض يعرض كل component ببيانات تجريبية، مع مبدّل RTL/LTR

## التشغيل
`npm install && npm run dev` للمعرض، `npm run build` للبناء والتحقق من الأنواع.

## Tailwind CSS + daisyUI (2026-12-16)
- tailwindcss 4.3.5 + @tailwindcss/vite + daisyui 5.8.3; vite plugin in vite.config.ts.
- Custom flat "garage" daisyUI theme in src/styles/components.css: deep navy base,
  gold primary, blue secondary; --depth/--noise 0, shadows removed (flat design).
- Components rewritten on daisyUI classes (btn/badge/card/stat/table/tabs/modal/
  input/select/toggle/join/menu/alert/toast/avatar/progress) with unchanged APIs;
  gm-* aliases remain only for layout scale (grid/stack/actions) and A4 print.
- index.html carries data-theme="garage" (inlined preview keeps theme via CSS vars).
