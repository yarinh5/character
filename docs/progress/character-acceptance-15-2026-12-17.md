# Character | קבלה פונקציונלית לפי 15 תשובות בעלי המוצר, 17.12.2026

**המלצה: הדגמה מקומית מבוקרת עם מידע סינתטי.** לא אישור מיזוג, לא אישור השקה ולא Product PASS. אין הבטחה למניעת צילומי מסך. להדגמת מדיה יש לקחת טיפול ולבחור נכסים בעלי נגזרת תקינה. אין צורך בחיבור חיצוני לצורך ההדגמה, אך סביבת הבדיקה אינה נשארת פועלת.

מקור ההחלטה: התשובות האחרונות של הבעלים, מול Character-Acceptance-15.md, תוכנית ההנדסה, [דרישות R01–R28](customer-requirements-2026-12-17.md) ו[טבלת הקבלה](ac01-ac34-acceptance-ledger.md). אלה מחליפות במפורש את מחיר הקרדיט הישן, ניקוד קבלת הודעה, מכסה משותפת לשני מטפלים ושיוך מתנה רק למציע התמונה. החלטה עסקית איננה ראיית בדיקה.

ענף מקומי `codex/character-client-changes`, בסיס `87cac2887fa5ceca008a270da46bc6bce2edaecc`. טביעת 143 נתיבי src ו־supabase ששונו או נוספו: `e4e5e5ba1bddc773e4460f777dde59760ff02245e36f9f53c4fabf1bbc751651` (SHA-256, מיון נתיבים, שם + NUL + UTF-8 עם LF + NUL). זו גרסת עץ עבודה, לא קומיט. לא בוצעו staging, Commit, Push, Merge או Deploy. לא שונו ה־main, ענף העיצוב, QA או הענן. הבדיקות אינן מול לקוחות אמיתיים.

## תוצאות לפי סעיף

״עבר״ מתייחס להתנהגות ולסביבה המצוינות בלבד. שמות ללא נתיב מלא מתייחסים לבדיקות תחת src/test או supabase/tests/database/v4_3. א–ג מתייחסים למסעות המפורטים בהמשך.

| סעיף             | ציפייה                                                                | תוצאה בפועל וראיה                                                                                                                                                                                                                                                                         | תיקון ומצב                                                                                                                                                                                                                                 |
| ---------------- | --------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| 1 • R01–02, R28  | 50 פעם אחת, 10 לשליחת טקסט, אימוג׳י או תמונה, מתנה במחירה בלבד        | א; ac15_charge_integrity: טקסט באורך המרבי, בדפדפן טקסט ארוך ואימוג׳י יחיד או רצף. יתרה 10 ירדה ל־0; ב־9 התקבלה insufficient_credits ללא תנועה. קריאה, פתיחה ותשובות לא יצרו חיוב נוסף.                                                                                                   | אימות זכאות גם בסיום העלאה, תיקון יתרה שהוצגה לאחר שחזור רכישה. **עבר**.                                                                                                                                                                   |
| 2 • R03–04       | שלוש תגובות לעובד במחזור, כולל תמונה וסטיקר, בלי ניקוד נכנס           | ב; ac15_charge_integrity, wp08_mixed_reply_cycle. הודעה ממתינה, שתי שיחות במקביל, מחזור חדש, איפוס במתנה ומניעת ניקוד כפול. ניסיון להעניק נקודות תגובה ישירות נדחה.                                                                                                                       | הוספת קבלת העברה לפי מזהה בקשה, סגירת אפשרות ליצירת ניקוד לא מבוסס, בלי לחסום התאמת מנהל כדין. **עבר**.                                                                                                                                    |
| 3 • R05          | 10% רק לזכאים ברגע התשלום                                             | ג; במתנה רגילה ובפתיחת תמונה ב־100: אפס זכאים הותירו 10 ללא חלוקה; יחיד 10; שלושה 3.333333, 3.333333, 3.333334; ארבעה 2.5 כל אחד.                                                                                                                                                         | יציאה מפורשת השאירה עובד מחובר וקיבל 0.4 מתוך 2. כעת שחרור חלון תקף מסמן לא מקוון, בלי שחלון ישן ינתק חדש. **עבר**.                                                                                                                        |
| 4 • R06–07       | רישום אישי מצטבר, סמל, סוג, כמות ושווי                                | ג; מובייל עובד ומחשב אדמין הראו אותו דוח: 18 מתנות, 1,140 קרדיטים, שלושה סוגים ותמונות תקינות. 9×Rose בשווי 900, 7×Heart בשווי 160 ושתי מתנות בשווי 80. גרסה משלימה של gift_sales_report עם מועד הקצאה סינתטי בחודש קודם לפני הוספה, בתוך rollback: 33/33.                                | שימור היסטוריית ההקצאות, בלי חישוב לפי המחיר החדש או המשמרת החדשה. אין ספירת ארבע הקצאות כארבע רכישות. **עבר**.                                                                                                                            |
| 5 • R08          | שם, סמל וחלק אישי לחמש שניות גם מחוץ לשיחה                            | א וג; operator-gift-alerts, gift_sales_report. שם בדוח האישי נשאר גם אחרי אובדן שיוך לשיחה, לא לאחר ביטול פעילות עובד; שם מחוק או דמוי דוא״ל מסונן. מקבל מחוץ לשיוך ראה שם בדוח אך קיבל 403 בקריאת הכרטיס.                                                                                | התראות ברצף, ספירת זמן כשהתוכן מוצג, אימות בעלות חוזר, מניעת כפילויות וחידוש אחרי כשל. **עבר בתרחישים שנבדקו**, מגבלת שחזור להלן.                                                                                                          |
| 6 • R04, R09–10  | קטלוג מתנות בתשלום לכל הדמויות; עובד לא מחויב                         | gift_sales_report, paid_sticker_idempotency, client-gift-picker, ב. נבדקו קטלוג משותף כולל שיוך ותיק, היסטוריה לאחר השבתה וסטיקר עובד במסגרת המכסה ללא חיוב או חלוקת מתנה.                                                                                                                | הותאמה ציפיית HTTP הישנה לקטלוג המשותף; המפעיל עצמו לא הורץ. **עבר ב־SQL וביישום**.                                                                                                                                                        |
| 7 • R11–12       | שתי תיקיות בשיחה בלבד; אין שליחה חוזרת גם מדמות אחרת                  | בדפדפן עובד במחשב ואדמין מורשה במובייל: 17 בתיקייה כללית, 18 בדמות. 1 שכבר נמסרה לא הופיעה. נכס כללי נמסר פעם אחת, נעלם גם בקטלוג הדמות השנייה, ניסיון חוזר נדחה ב־media_asset_already_delivered_to_client והנכס לא הוחזר בפרופיל הציבורי שנבדק.                                          | בדיקה חוזרת של הזכות בעת מסירה אחרי שינוי שיוך. **עבר**. נבדקו גם שליחה פתוחה ונעולה בידי אדמין בלבד לאחר לקיחת טיפול ושלילת הגישה לאחר העברה.                                                                                             |
| 8 • R13–14       | מחיר אדמין, בחירת מתנה, תצוגה מוגנת ורכישה מתוך התמונה                | א; ac15_media_authority, gift-attachment-preview. מתנה רגילה זהה לא פתחה, מזהה מתנה אחר נדחה, לפני זכאות 404 למקור. בנכס ללא נגזרת הוצגו נעילה ומחיר בלי מקור.                                                                                                                            | זיכרון המקודד של ImageMagick הוחזר אחרי תום חייו. בהעלאה רציפה שנייה לא נוצרה נגזרת. העתקה בתוך שני callbacks של הקידוד; 4/4 העלאות רצופות יצרו נגזרות WebP בגודל 64,64,58,66 בתים. **עבר לנכסים תקינים**; אין יצירה בדיעבד לנכסים ותיקים. |
| 9 • R15–16       | 60 שניות מקוריות לחזרה; צפייה רציפה נשמרת                             | א; ac15-media-continuity, gift-final-frame, regular-media-window. הסתרת הדף דומתה בדפדפן באירוע visibilitychange: נסגר וחזר לפני המועד ללא חיוב. תמונה רגילה חד־פעמית נדחתה בפתיחה שנייה ב־view_once_already_opened.                                                                      | בדיקת גישה חוזרת ושמירת צפייה טעונה בלבד בעת ניתוק. בשבר השנייה האחרון הוחלף עיגול תוקף לאפס במסירת בתים ללא מטמון ובבדיקה חוזרת של המועד, ללא הארכה. **עבר**.                                                                             |
| 10 • R17         | העדפה למניעת צילום במכשיר                                             | אתר אינו שולט בצילום של מערכת ההפעלה או במצלמה אחרת. נבדקו גישת מקור, טשטוש והסתרת התמונה במעבר לרקע מדומה, לא חסימת צילום מסך.                                                                                                                                                           | **לא הוכח ולא מסומן כעבר.** מכשיר פיזי לא נבדק. סימן מים והרחבת טשטוש הרקע לכל הצ׳אט הם אפשרויות הרתעה להחלטה, לא הגנות מוחלטות.                                                                                                           |
| 11 • R18         | חלון עובד חדש מחליף ישן, לא אדמין                                     | operator_work_window, operator-work-window. לשונית באותו הקשר ואחריה הקשר מובייל נפרד החליפו בעלות; רענון הישן לא השתלט. בשתי כניסות GoTrue נפרדות: קריאה חדשה 200, קריאה, heartbeat ושליחה מהישן 403. שני חלונות אדמין נשארו פעילים.                                                     | לפני התיקון החלון הישן קרא 200. נוספו שערי קריאה, בדיקת בעלות במסירת REST ו־Realtime, טיפול ברענון, ושמירת תשובת 204 ללא גוף לאישור קריאה. **עבר במסלולים שנבדקו**. ראו גבולות להלן.                                                       |
| 12 • R19–20      | שני שדות, כללי ולפי שיחה; שמירה בטוחה                                 | customer-info-updates, customer_info_updates. בדפדפני אדמין מידע זהה בשתי דמויות, הערה מקומית רק בראשונה. כששני מטפלים מורשים שמרו אותה גרסה בשתי שיחות, רק אחד הצליח, השני קיבל customer_info_conflict. ההודעות לא השתנו. לקוחות נדחו.                                                   | שחזור טיוטה רק לאותו הקשר לאחר אימות, הסתרה בעת אובדן גישה ומניעת שימוש בתשובה ישנה. **עבר**.                                                                                                                                              |
| 13 • R21–22, R24 | גיל, ביו מלא אחד, תגיות נפרדות וריבוי תחומי עניין                     | discovery_ac15, admin-character-workspace, client-character-profile. נבדקו שינוי ומחיקת ביו, תקציר ותיק עצמאי, 80 תווים בתגית, תצוגת כרטיס וסינון לפי תגיות.                                                                                                                              | סימון תקציר שנוצר אוטומטית, שמירת טקסט היסטורי ידני והגבלת אורך התגית לפי החוזה הקיים. **עבר**.                                                                                                                                            |
| 14 • R23         | שיוך אוטומטי לשני הכיוונים כולל קיימים, שימור חריגים                  | ac15_assignment_continuity, character_assignment_defaults, character_creation_assignments. כוסו הזמנה, הפעלה מחדש, החרגה, חסימה, כשל חלקי ובחירת 51 דמויות. במסד הדפדפן הוספה והסרה דרך אדמין נשמרו גם לאחר אתחול PostgreSQL וחישוב ברירות המחדל.                                         | תוקנו השלמת שיוכים בהפעלה והחרגות בהזמנות ובבחירות חלקיות. **עבר**.                                                                                                                                                                        |
| 15 • R25–27      | חיתוך לפי תחום אחד לפחות, הרחבה אוטומטית, סימון מרחק, אין חיווי מחזור | discovery_ac15, discovery-multi-interest, client-discovery-states. 0 ללא הגבלת תחום; 1 התאמה בודדת; 2, 3 ו־4 בחיבור ״או״. בהיעדר התאמה ההצעה ללא מסנני גיל, עיר, מרחק ותחומים, תוך שמירת הבחירה וההרשאות. בדפדפן 1 ק״מ: סומן ״מחוץ לטווח המרחק שנבחר״ בלי מחזור. מלאי ריק ושגיאה מובחנים. | תוקנו גבול גיל 80+, ידיות טווח, רווחים בתגיות והרחקת כרטיס מטמון שנשללה הגישה אליו. נתוני בדיקה לא ייחודיים גרמו לכשל רק במסד עם מלאי קיים; תוקנו התגיות בלבד ו־12/12 בשני המסדים. **עבר**.                                                |

## תרחישים משולבים

**א. חיוב, מעבר לעובד ב׳ ופתיחת תמונה.** בחשבונות הסינתטיים 106 ו־107 שתי בקשות מענק מקבילות השאירו 50 פעם אחת. טקסט ואימוג׳י: 50 ← 40 ← 30. חסימת בקשת ההעלאה בדפדפן השאירה 30; העלאה תקינה השאירה 20. אין נקודות נכנסות. א׳ הציע תמונה תמורת Heart וקיבל נקודת תגובה. לאחר המעבר לב׳, תצוגה מטושטשת 8×6 לא שינתה יתרה. הלחיצה מתוך התמונה חייבה 20, ללא תוספת, ונשאר 0. לכל עסקה: תנועה שלילית אחת, הודעת מתנה אחת, אירוע חלוקה אחד, ארבע הקצאות של 0.5. נמדד הפרש מיומני החיוב והניקוד ממש לפני התשלום.

- 106: בקשת הפתיחה הראשונה נקטעה אחרי התשלום. לחיצה חוזרת פתחה בלי תשלום. בסביבות שנייה 10 נסגרה התמונה והדף נטען מחדש. בחזרה ב־40.56 שניות מזהה החלון נשאר זהה והתוקף המקורי 60 שניות. בדיקת השרת ב־59.16: HTTP 200, ‏1,262 בתים; ב־60.17 וב־61.14: HTTP 404. ב־90.16 התמונה שנטענה לפני הפקיעה נותרה גלויה; בסגירה חזר כפתור הרכישה, לא היה חיוב נוסף.
- 107: לחיצה כפולה. ארבעה חלונות עובדים ב־settings (אחד בהדמיית מובייל) הראו כל אחד התראה בודדת עם סמל טעון, שם ו־0.5. דגימת נראות DOM כל 50 מ״ש: 4,998 / 5,006 / 5,001 / 4,998 מ״ש. בקריאת הביניים ב־106 הגלאי הישן חיפש Sonner במקום התור החדש; לא השתמשנו בה כראיה להתראות.
- ביקורת שלילית 102: 19 קרדיטים מול מחיר 20, שתי בקשות מקבילות הוחזרו עם 400 וללא חיוב, הקצאה, פתיחה או התראת לקוח זה. בדיקות נפרדות: ארבע שליחות מקבילות באותו מזהה נתנו הודעה וחיוב אחד, ושימוש שונה באותו מזהה נדחה.

**ב. מכסת תגובות.** 104: הודעת לקוח בתור; א׳ ענה פעמיים, שתי בקשות זהות להעברת השיחה החזירו אותו מחזור, וב׳ ענה פעמיים. הפרשים 2 ו־2, לא הכלל הקודם 2 ו־1. שלישית הביאה את ב׳ ל־3. אחרי קבלת חלון חדש ושידור ההעברה מחדש לא נוצר מחזור. שחזור העברת א׳ הוחזר כ־admin_transfer_superseded. סטיקר מהיר מדי נדחה לפי מגבלת שתי השניות הקיימת; לאחריה הרביעית נשלחה והוסיפה 0. מתנה מהלקוח הוסיפה 0.5 לב׳ דרך הקופה בלבד, והתגובה הבאה שלו הוסיפה 1. ניסיון העברה נוסף לעובד מלא בתרחיש מדיה נפרד נדחה כצפוי; התרחיש הושלם עם מטפל פנוי.

**ג. זכאות ברגע הרכישה.** 108: א׳ הציע Rose, ב׳ קיבל טיפול, א׳ שחרר את החלון. שתי בקשות עם מפתחות נפרדים החזירו אותה רכישת תמונה. בנוסף נשלחה מתנה רגילה, כל אחת במחיר 100. שתי הודעות, שני חיובים, שתי חלוקות; 5 נקודות בסך הכול לכל אחד מארבעת הזכאים ו־0 למציע. שתי התראות נפרדות אצל ב׳ כ־4,998 ו־4,999 מ״ש. דוח ב׳ גדל ב־2 וב־200; התחברות מחדש של א׳ לא הוסיפה הקצאות. שינוי מצב המחוברים, העברה והחלפת מחיר 100 ל־110 לא שינו את הדוח; מחיר הבדיקה הוחזר. נבדקה החלפת זכאים, לא המתנה למעבר משמרת קלנדרי אמיתי.

## השלמה: שליחת מדיה לאחר לקיחת טיפול (AC04, R11–12)

- שוחזרו כפתור מושבת ו־`admin_operator_profile_required` לאחר לקיחה. הבורר ומסלולי הקטלוג, הבחירה, הביטול והתצוגה המקדימה תלויים כעת בטיפול תקף ומתועד, לא בשיוך עובד. בביטול תוקנה קריאה לרשומת עובד שלא אותחלה. מסירת התמונה עדיין דורשת את מזהה המחזור הנכון. מסלולי עובד וסטיקר נפרד לא הורחבו.
- ביעד המשולב המבודד הוחלה רק מיגרציה 246 מעל 245. ספירות וטביעות תוכן של 15 טבלאות זהות לפני ואחרי. אחר כך נוצרו שני חשבונות סינתטיים. לפני לקיחה: תפקיד admin בלבד, ללא רשומת עובד, הבורר חסום. אחרי לקיחה: מזהה פנימי לא פעיל של מנגנון הבעלות הקיים, ללא תפקיד עובד, שיוך לדמות או תנועת ניקוד לאדמין.
- בדפדפן: אדמין בהדמיית מובייל ולקוח במחשב. תמונה פתוחה מהתיקייה הכללית הופיעה פעם אחת בזמן אמת בגודל 540×400, היתרה נשארה 50. תמונה מתיקיית הדמות הוצגה מטושטשת (8×6); נפתחה בגודל מלא ברכישת המתנה שנבחרה. בדיקת הכפתור ציפתה תחילה ל־40 במקום 20 בקטלוג ובצילום המחיר. המשך מאותה הודעה ללא שליחה נוספת: 50→30. במסד שתי מסירות, שני נכסים שונים.
- העברה לעובד בתפוסה מלאה נדחתה. אדמין שני לקח טיפול בעוד תמונה שלישית בבחירה. הבורר נסגר והושבת ללא רענון. שליחה, בחירה ובקשת ניקוי מהחלון הישן נדחו ב־`admin_takeover_required`. בקטלוג הבעלים החדש הבחירה הישנה פקעה והתמונה הייתה זמינה. אין מסירה שלישית.
- מסד: 82/82 סוויטות, 2,473/2,473 בדיקות כולל 34 לבעלות אדמין. טביעת 12 קובצי המעבר מ־234 עד 246 ב־LF: `1bfa1d99e1b2c8f6b6101f01e154a2bae3baee53e875bdaaab1b87a8e8771775`. יישום: 40/40 בארבע סוויטות ממוקדות, TypeScript ו־ESLint בשני קובצי הממשק והבדיקה עברו. לא הורצו שוב הבנייה וכלל בדיקות היישום. ששת השירותים שהופעלו הוחזרו לעצירה; כל 12 קונטיינרי הבדיקה במצב Exited.

## היקף האימות הקודם (עד 245)

התוצאות בסעיף זה קדמו לתיקון המדיה, בטביעת 141 הנתיבים `0b11264fa1ec6b28bbcc6088b126363097a79684b292fd6015788619c9df167a`.

- בדיקות עצמאיות של שישה תחומים: חיובים ומכסות, דוחות והתראות, מדיה, חלונות עבודה, שיוכים, דמויות וגילוי. האינטגרציה נבדקה בנפרד. נתוני משתמשים והרשאות סינתטיים בלבד. בדפדפן Chromium דרך Playwright: לקוח במחשב ובמובייל, עובד במחשב ובמובייל ואדמין במחשב ובמובייל. מובייל הוא הדמיה 390×844, מחשב 1440×960. אין טענה שכל צירוף של מסך ומכשיר נבדק.
- יעד משולב: PostgreSQL ‏02f0d1a016a6 ברשת none, ללא ports מפורסמים או mounts, עם GoTrue, PostgREST, Storage ו־Realtime מקומיים. תעבורת הדפדפן הוגבלה למארח המקומי ולמתאם הבדיקות. אותו מסד שימש את הדפדפן, קריאות HTTP ובדיקות היומן. נוספו חמש מיגרציות קדימה ל־240 בלבד. מסד הדפדפן עבר גם 105 בדיקות SQL לשליטה בחלון, חיובים ומדיה, ועוד 12 ל־Discovery. אינן מתווספות לספירה הכוללת.
- במקביל למסד המשולב שימש **מסד נפרד** 8efce098f241 לבידוד סוויטות pgTAP. בסיס 234, כל 11 קובצי המעבר עד 245 הוחלו בכל עסקת בדיקה והוחזרו לאחור. SHA-256 של SQL משורשר ב־LF: `719a4340b1585265b38e7c4a651831901f72053bcafdd7456360306f0b69cb14`. זה מבחן מעבר עם 245 שלבים, לא התקנה נקייה מאפס ולא טענה שכל 82 הסוויטות רצו על מסד הדפדפן.
- pgTAP: בתחילה 81/82 קבצים עברו. המלאי לא כלל את admin_reassign_conversation_once. הוא סווג ככותב מחייב באותו מחסום כתיבה, ולא הוחרג מהבדיקה. handling_shadow_foundation עבר 256/256; סופי **82/82 קבצים, 2,460/2,460 בדיקות**. תרחיש החודש המשלים אינו נספר שוב.
- `vitest run --maxWorkers=2 --reporter=dot --silent`: סופי **1,275/1,275, 115 קבצים**. לפני העתקת מאגר הקידוד נכשלה הרגרסיה החדשה; אחרי התיקון עברו 72 בדיקות ממוקדות ואז המלאה. גם 46 הבדיקות הממוקדות מהסבב הקודם הן חזרה על תחומים בסוויטה המלאה ולא 46 תוצאות עצמאיות להוספה. לא שוחזרה מפת מזהים פרטנית של הריצה ההיסטורית.
- `node --test supabase/tests/database/v4_3/*.offline.test.mjs supabase/tests/concurrency/*.offline.test.mjs`: **104/104**. TypeScript ובניית Vite מקומית עברו. בבנייה נשארו אזהרות inputValidator ומפת מקור של CSS. אחרי תיקון סיומות שורה בלבד בחמישה קבצים: ESLint אפס שגיאות. שלוש אזהרות Fast Refresh בגבולות רכיבים/יצוא ב־CustomerInfoPanel.tsx:83, OperatorLayout.tsx:50, giftAlerts.tsx:19 ואחת על תלות fetchedCharacter ב־useDiscovery.ts:207. האזהרה החמישית הקודמת על גישה ל־ref בניקוי ב־CustomerInfoPanel אינה מופיעה לאחר תיקון מחזור החיים. לא הושתקו כללים.
- כל ששת השירותים שהופעלו הוחזרו לעצירה: 02f0d1a016a6, 18cc1d520a8b, b4456d4b63c4, f42dda69b193, aafbe5cb0c5c, 8efce098f241. המצב הסופי של כל 12 הקונטיינרים עם תווית המשימה Exited. PostgREST יצא ב־255 בעת העצירה, OOMKilled=false. לפני ואחרי אתחול המסד הסינתטי בלבד נבדקו תוכן וספירות של 16 טבלאות כולל 20 חשבונות, 73 הודעות וחריגי שיוך. לא נמחקו קונטיינרים או נתוני בדיקה.

## מגבלות והכרעות

- **לא הורץ:** מפעיל HTTP המלא של Supabase CLI, כולל paid_sticker, media_authorization, authorized_read_access_revocation, authorization_new ו־active_new_responsibility_send. לא הורצו מפעילי המקביליות הרשמיים claim, handling-shadow, cycle-bound-send, ac22-gift-purchase ו־read-access-revocation. הם דורשים זיהוי של פרויקט CLI מקומי ופורטים ממופים; היעד המבודד אינו כזה. אין מעבר ליעד ברירת מחדל ואין עקיפת בדיקת היעד. החלופות היו עסקאות pgTAP ובקשות HTTP מקבילות אמיתיות לתרחישים המפורטים בלבד.
- Edge נבדק ממקור TypeScript מקומי במתאם Node עם מעבד WASM, לא על Deno/Kong מלא. לא נבדקו CORS של שער מסחרי, טלפון פיזי, רשת סלולרית, מניעת צילום מערכת, עומס WP12 או תשתית מתארחת. ניתוק הרשת והסתרת הדף היו הדמיות מבוקרות. לא נבדק נתיב שדרוג במסד לקוחות.
- אותה זהות GoTrue בשתי לשוניות אינה מזהה שתי לשוניות בפני עצמה. נבדקו בעלות החלון, חסימת REST וסינון מסירת עדכונים ביישום; אין טענה לבידוד מוחלט של מסגרות WebSocket גולמיות בין לשוניות עם JWT זהה. אחרי החלפת חלון, קריאות ניקוי נוכחות מהחלון הישן נדחו ב־403 כנדרש. שחזור התראות מהשרת מוגבל לדקה. אין הבטחת תור מתמשך בין מכשירים אחרי ניתוק ממושך.
- לא הוספו מגבלת מינימום או מקסימום לכמות תגיות, אפשרות רכישה לצמיתות, תוקף לבחירת העובד לתמונה רגילה או סימני מים. לא נדרשת החלטה על הצעות אלה לשם ההדגמה הנוכחית.

## רשימת קבצים

כל ההפרשים המקומיים מול הבסיס, כולל עבודת המימוש שכבר הייתה בעותק לפני סבב הקבלה, בדיקות חדשות ותיעוד. זו אינה טענה שכל קובץ ברשימה נכתב בסבב הזה. קבצי עבודה זמניים מחוץ ל־Git אינם נכללים.

```text
Product Specification and Work Plan 2026-10-06.md
docs/progress/ac01-ac34-acceptance-ledger.md
docs/progress/character-acceptance-15-2026-12-17.md
docs/progress/customer-requirements-2026-12-17.md
src/components/admin/CharacterMediaDialog.tsx
src/components/chat/ClientMediaUploadButton.tsx
src/components/chat/CustomerInfoPanel.tsx
src/components/chat/GiftAttachmentPreview.tsx
src/components/chat/GiftPhoto.tsx
src/components/chat/MessageAttachment.tsx
src/components/chat/StickerPicker.tsx
src/components/discovery/DiscoveryCard.tsx
src/components/discovery/DiscoveryDeck.tsx
src/components/discovery/DiscoveryFilters.tsx
src/components/operator/OperatorLayout.tsx
src/components/operator/OperatorMediaPicker.tsx
src/components/operator/giftAlerts.tsx
src/hooks/useDiscovery.ts
src/hooks/useMediaViewUrl.ts
src/hooks/useMessageAttachmentAccessMap.ts
src/hooks/useOperatorNewQueue.ts
src/hooks/useOperatorWorkWindow.ts
src/integrations/supabase/types.ts
src/lib/admin-operators.functions.ts
src/lib/admin-users.functions.ts
src/lib/characterBio.ts
src/lib/invites.functions.ts
src/lib/operatorPerformance.ts
src/routes/admin.characters.tsx
src/routes/admin.conversations.$conversationId.tsx
src/routes/admin.credits.tsx
src/routes/admin.operators.tsx
src/routes/admin.stickers.tsx
src/routes/app.characters.$characterId.tsx
src/routes/app.characters.tsx
src/routes/app.chat.$conversationId.tsx
src/routes/operator.analytics.tsx
src/routes/operator.chat.$conversationId.tsx
src/routes/operator.index.tsx
src/routes/operator.settings.tsx
src/test/ac15-charge-transfer.test.tsx
src/test/ac15-media-continuity.test.tsx
src/test/admin-character-media-states.test.tsx
src/test/admin-character-workspace.test.tsx
src/test/admin-chat-handling.test.tsx
src/test/admin-credit-packages.test.tsx
src/test/admin-operator-role-server.test.ts
src/test/admin-operator-workspace.test.tsx
src/test/admin-user-directory-server.test.ts
src/test/client-character-profile.test.tsx
src/test/client-chat-accessibility.test.tsx
src/test/client-discovery-states.test.tsx
src/test/client-gift-picker.test.tsx
src/test/client-media-upload.test.tsx
src/test/client-withdraw-like.test.tsx
src/test/customer-info-updates.test.tsx
src/test/discovery-city-distance.test.tsx
src/test/discovery-multi-interest.test.tsx
src/test/gift-attachment-flow.test.tsx
src/test/gift-attachment-preview.test.tsx
src/test/gift-final-frame.test.tsx
src/test/gift-preview-processing.test.ts
src/test/gift-sales-report.test.tsx
src/test/http-fixture-target.test.ts
src/test/operator-cycle-send.test.tsx
src/test/operator-gift-alerts.test.tsx
src/test/operator-layout-guard.test.tsx
src/test/operator-media-picker-wp05.test.tsx
src/test/operator-online-routing.test.tsx
src/test/operator-queue-realtime.test.tsx
src/test/operator-self-update.test.tsx
src/test/operator-work-window-mock.ts
src/test/operator-work-window.test.tsx
supabase/functions/_shared/timed-media-signing.ts
supabase/functions/media-view-url/index.ts
supabase/functions/process-character-media/gift-preview.ts
supabase/functions/process-character-media/index.ts
supabase/migrations/20261217090000_operator_work_window.sql
supabase/migrations/20261217090500_character_creation_assignments.sql
supabase/migrations/20261217091000_client_charges_and_rewards.sql
supabase/migrations/20261217092000_discovery_multi_interest.sql
supabase/migrations/20261217093000_client_paid_gift_catalog.sql
supabase/migrations/20261217095000_gift_sales_report.sql
supabase/migrations/20261217100000_gift_reopen_receipt.sql
supabase/migrations/20261217102000_customer_info_updates.sql
supabase/migrations/20261217103500_gift_preview.sql
supabase/migrations/20261217104500_operator_lead_work_window.sql
supabase/migrations/20261217105000_gift_attachment_revocation.sql
supabase/migrations/20261217110000_worker_reply_scoring.sql
supabase/migrations/20261217111000_shared_customer_info.sql
supabase/migrations/20261217112000_operator_work_window_takeover.sql
supabase/migrations/20261217113000_character_assignment_defaults.sql
supabase/migrations/20261217114000_discovery_card.sql
supabase/migrations/20261217115000_gift_participation.sql
supabase/migrations/20261217120000_ac15_assignment_continuity.sql
supabase/migrations/20261217121000_ac15_media_authority.sql
supabase/migrations/20261217122000_ac15_charge_integrity.sql
supabase/migrations/20261217123000_ac15_discovery_tags.sql
supabase/migrations/20261217124000_ac15_window_reads_presence.sql
supabase/migrations/20261217130000_ac15_admin_takeover_media.sql
supabase/tests/concurrency/ac22-gift-purchase-concurrency.mjs
supabase/tests/concurrency/claim-concurrency.mjs
supabase/tests/concurrency/cycle-bound-send-concurrency.mjs
supabase/tests/concurrency/handling-shadow-concurrency.mjs
supabase/tests/concurrency/operator-work-window.mjs
supabase/tests/concurrency/operator-work-window.offline.test.mjs
supabase/tests/concurrency/read-access-revocation-concurrency.mjs
supabase/tests/database/v4_3/ac15_assignment_continuity.test.sql
supabase/tests/database/v4_3/ac15_charge_integrity.test.sql
supabase/tests/database/v4_3/ac15_media_authority.test.sql
supabase/tests/database/v4_3/active_new_responsibility_send.test.sql
supabase/tests/database/v4_3/admin_role_conversation_takeover.test.sql
supabase/tests/database/v4_3/authorized_read_access_revocation.test.sql
supabase/tests/database/v4_3/character_assignment_defaults.test.sql
supabase/tests/database/v4_3/character_creation_assignments.test.sql
supabase/tests/database/v4_3/client_text_send_retry.test.sql
supabase/tests/database/v4_3/customer_info_updates.test.sql
supabase/tests/database/v4_3/cycle_bound_operator_send.test.sql
supabase/tests/database/v4_3/discovery_ac15.test.sql
supabase/tests/database/v4_3/discovery_multi_interest.test.sql
supabase/tests/database/v4_3/gift_attachment_revocation.test.sql
supabase/tests/database/v4_3/gift_sales_report.test.sql
supabase/tests/database/v4_3/handling_claim_expiry.test.sql
supabase/tests/database/v4_3/handling_shadow_foundation.test.sql
supabase/tests/database/v4_3/operator_chat_report_retry.test.sql
supabase/tests/database/v4_3/operator_client_message_rewards.test.sql
supabase/tests/database/v4_3/operator_lead_work_window.test.sql
supabase/tests/database/v4_3/operator_text_send_retry.test.sql
supabase/tests/database/v4_3/operator_work_window.test.sql
supabase/tests/database/v4_3/ownership_new.test.sql
supabase/tests/database/v4_3/p06a_registration_eligibility.test.sql
supabase/tests/database/v4_3/paid_sticker_idempotency.test.sql
supabase/tests/database/v4_3/post_audit_read_sequence.test.sql
supabase/tests/database/v4_3/scoped_conversation_lock_cleanup.test.sql
supabase/tests/database/v4_3/staff_directory_performance_and_reads.test.sql
supabase/tests/database/v4_3/wp02_handling_allocation.test.sql
supabase/tests/database/v4_3/wp04_profile_discovery_leads.test.sql
supabase/tests/database/v4_3/wp06_client_media_uploads.test.sql
supabase/tests/database/v4_3/wp07_wp08_gift_points.test.sql
supabase/tests/database/v4_3/wp08_mixed_reply_cycle.test.sql
supabase/tests/database/v4_3/wp11_operator_self_update_columns.test.sql
supabase/tests/http/active_new_responsibility_send.integration.test.ts
supabase/tests/http/authorization_new.integration.test.ts
supabase/tests/http/authorized_read_access_revocation.integration.test.ts
supabase/tests/http/media_authorization.integration.test.ts
supabase/tests/http/paid_sticker.integration.test.ts
supabase/tests/http/v4_3_http_fixtures.ts
```
