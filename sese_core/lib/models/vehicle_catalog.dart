import 'vehicle_category.dart';

/// "Other" sentinel appended to every dropdown — selecting it expands a
/// free-text field for custom details.
const String otherOption = 'Other';

/// Vehicle groups driving make/model catalogs.
enum VehicleCatalogGroup { motor, van, truck, bike, tricycle, cycle }

VehicleCatalogGroup catalogGroupFor(VehicleCategory category) {
  switch (category) {
    case VehicleCategory.bicycle:
      return VehicleCatalogGroup.cycle;
    case VehicleCategory.motorcycle:
      return VehicleCatalogGroup.bike;
    case VehicleCategory.tricycle:
      return VehicleCatalogGroup.tricycle;
    case VehicleCategory.van:
      return VehicleCatalogGroup.van;
    case VehicleCategory.truck:
      return VehicleCatalogGroup.truck;
    case VehicleCategory.car:
      return VehicleCatalogGroup.motor;
  }
}

/// Makes per catalog group (spec lists, each plus "Other" at render time).
const Map<VehicleCatalogGroup, List<String>> catalogMakes = {
  VehicleCatalogGroup.motor: [
    'Toyota',
    'Honda',
    'Hyundai',
    'Kia',
    'Nissan',
    'Lexus',
    'Mercedes-Benz',
    'Volkswagen',
    'Peugeot',
  ],
  VehicleCatalogGroup.van: [
    'Toyota',
    'Mercedes-Benz',
    'Ford',
    'Nissan',
    'Volkswagen',
    'Peugeot',
    'Hyundai',
    'Suzuki',
  ],
  VehicleCatalogGroup.truck: [
    'Mercedes-Benz',
    'Mack',
    'MAN',
    'Iveco',
    'DAF',
    'Sinotruk',
    'Isuzu',
    'Mitsubishi Fuso',
    'Hino',
    'Dongfeng',
    'Toyota',
  ],
  VehicleCatalogGroup.bike: [
    'Bajaj',
    'TVS',
    'Honda',
    'Haojue',
    'Daylong',
    'Jincheng',
  ],
  VehicleCatalogGroup.tricycle: [
    'Bajaj',
    'TVS',
    'Piaggio',
    'Atul',
    'Daylong',
  ],
  VehicleCatalogGroup.cycle: [
    'Phoenix',
    'Trinx',
    'Giant',
    'Trek',
    "B'Twin",
  ],
};

/// Category-scoped models per make so Tricycle (Keke) never mixes with
/// Motorcycle models (and Honda car models never mix with Honda bikes).
const Map<VehicleCatalogGroup, Map<String, List<String>>> catalogModelsByGroup = {
  VehicleCatalogGroup.motor: {
    'Toyota': ['Corolla', 'Camry', 'RAV4', 'Hilux', 'Hiace', 'Land Cruiser'],
    'Honda': ['Civic', 'Accord', 'CR-V', 'City'],
    'Hyundai': ['Elantra', 'Sonata', 'Tucson', 'Accent'],
    'Kia': ['Cerato', 'Rio', 'Sportage', 'Sorento'],
    'Nissan': ['Altima', 'Sentra', 'Sunny', 'Patrol'],
    'Lexus': ['ES', 'RX', 'LX'],
    'Mercedes-Benz': ['C-Class', 'E-Class', 'Sprinter'],
    'Volkswagen': ['Jetta', 'Passat', 'Transporter'],
    'Peugeot': ['301', '308', 'Boxer'],
  },
  VehicleCatalogGroup.van: {
    'Toyota': ['Hiace', 'Sienna', 'LiteAce', 'TownAce'],
    'Mercedes-Benz': ['Sprinter', 'Vito', 'V-Class'],
    'Ford': ['Transit', 'Tourneo', 'Econoline'],
    'Nissan': ['Urvan', 'NV350', 'NV200'],
    'Volkswagen': ['Transporter', 'Crafter', 'Caddy'],
    'Peugeot': ['Boxer', 'Partner', 'Expert'],
    'Hyundai': ['H-1', 'Staria', 'H350'],
    'Suzuki': ['Every', 'Carry Van'],
  },
  VehicleCatalogGroup.truck: {
    'Mercedes-Benz': ['Actros', 'Atego', 'Axor', '911'],
    'Mack': ['Granite', 'CH613', 'Pinnacle', 'Vision'],
    'MAN': ['TGA', 'TGS', 'TGX', 'TGL'],
    'Iveco': ['EuroCargo', 'Stralis', 'Trakker', 'Daily Truck'],
    'DAF': ['XF', 'CF', 'LF', '95XF'],
    'Sinotruk': ['Howo 371', 'Howo A7', 'Howo TX'],
    'Isuzu': ['NPR', 'NQR', 'FSR', 'FTR'],
    'Mitsubishi Fuso': ['Canter', 'Fighter', 'Super Great'],
    'Hino': ['300 Series', '500 Series', '700 Series'],
    'Dongfeng': ['Captain', 'KR', 'KL'],
    'Toyota': ['Dyna', 'Hilux Pickup'],
  },
  VehicleCatalogGroup.bike: {
    'Bajaj': ['Pulsar 220', 'Boxer 125', 'Boxer 150'],
    'TVS': ['HLX 125', 'HLX 150', 'Apache RTR'],
    'Honda': ['CG125', 'CB125F', 'Ace 125'],
    'Haojue': ['DK125', 'TF125'],
    'Daylong': ['DY125', 'DY150'],
    'Jincheng': ['JC125', 'JC150'],
  },
  VehicleCatalogGroup.tricycle: {
    'Bajaj': ['RE (Keke)', 'Maxima (Keke)', 'Compact (Keke)'],
    'TVS': ['King Deluxe (Keke)', 'King Duramax (Keke)', 'King Kargo (Keke)'],
    'Piaggio': ['Ape City (Keke)', 'Ape Extra (Keke)'],
    'Atul': ['Gem Paxx (Keke)', 'Gem Cargo (Keke)'],
    'Daylong': ['DY200 (Keke)'],
  },
  VehicleCatalogGroup.cycle: {
    'Phoenix': ['Road 700C', 'City 26"'],
    'Trinx': ['M116 26"', 'Tempo 700C'],
    'Giant': ['Escape 3', 'Talon 29"'],
    'Trek': ['Marlin 5', 'FX 2'],
    "B'Twin": ['Riverside 500', 'Triban RC 100'],
  },
};

/// Returns the strictly category-filtered model list for [category] and [make].
List<String>? catalogModelsFor(VehicleCategory category, String? make) {
  if (make == null) return null;
  final group = catalogGroupFor(category);
  return catalogModelsByGroup[group]?[make] ?? catalogModels[make];
}

/// Contextual models per make (plus "Other" at render time). Makes absent
/// here fall back to free text.
const Map<String, List<String>> catalogModels = {
  // Cars / vans / trucks
  'Toyota': ['Corolla', 'Camry', 'RAV4', 'Hilux', 'Hiace', 'Land Cruiser'],
  'Honda': ['Civic', 'Accord', 'CR-V', 'City'],
  'Hyundai': ['Elantra', 'Sonata', 'Tucson', 'Accent'],
  'Kia': ['Cerato', 'Rio', 'Sportage', 'Sorento'],
  'Nissan': ['Altima', 'Sentra', 'Sunny', 'Patrol'],
  'Lexus': ['ES', 'RX', 'LX'],
  'Mercedes-Benz': ['C-Class', 'E-Class', 'Sprinter'],
  'Volkswagen': ['Jetta', 'Passat', 'Transporter'],
  'Peugeot': ['301', '308', 'Boxer'],
  // Motorcycles / keke
  'Bajaj': ['Pulsar 220', 'Boxer 125', 'Qute (Keke)', 'RE (Keke)'],
  'TVS': ['HLX 125', 'HLX 150', 'King Deluxe (Keke)'],
  'Haojue': ['DK125', 'TF125'],
  'Daylong': ['DY125', 'DY150'],
  'Piaggio': ['Ape (Keke)'],
  'Jincheng': ['JC125', 'JC150'],
  // Bicycles
  'Phoenix': ['Road 700C', 'City 26"'],
  'Trinx': ['M116 26"', 'Tempo 700C'],
  'Giant': ['Escape 3', 'Talon 29"'],
  'Trek': ['Marlin 5', 'FX 2'],
  "B'Twin": ['Riverside 500', 'Triban RC 100'],
};

/// Shared color palette (plus "Other" at render time).
const List<String> catalogColors = [
  'Black',
  'White',
  'Silver',
  'Grey',
  'Blue',
  'Red',
  'Yellow',
  'Green',
  'Orange',
  'Gold',
  'Brown',
];

/// Manufacture years from the current year down to 1995.
List<int> catalogYears({int minYear = 1995}) {
  final current = DateTime.now().year;
  return [for (var y = current; y >= minYear; y--) y];
}
