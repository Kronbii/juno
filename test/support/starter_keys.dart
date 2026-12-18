/// Tests written before the December 2026 starter lists name categories by
/// their old keys; this maps them to the starter that took their place
/// (see `starterCategories` and `starterNameFor`). New keys pass through.
String starterKey(String key) => switch (key) {
  'Food & Outings' || 'Outings' => 'p:Outings',
  'Dates' => 'p:Dates',
  'Groceries' => 'h:Groceries',
  'Transportation' => 'p:Transportation',
  'Personal Care' || 'Other' || 'Learning & Tech' => 'p:Other',
  'Utilities' || 'Electricity' => 'h:Electricity',
  'Internet' => 'h:Internet',
  'Rent' => 'h:Rent',
  'Clothes & Accessories' || 'Shopping' => 'p:Shopping',
  'Subscriptions' => 'p:Subscriptions',
  'household:Subscriptions' => 'h:Subscriptions',
  _ => key,
};
