import 'package:material_ui/material_ui.dart';

enum ItemCategory {
  phone('phone', 'Phone', Icons.smartphone),
  laptop('laptop', 'Laptop', Icons.laptop_mac),
  wallet('wallet', 'Wallet', Icons.account_balance_wallet_outlined),
  idCard('id_card', 'ID Card', Icons.badge_outlined),
  keys('keys', 'Keys', Icons.key_outlined),
  bottle('bottle', 'Bottle', Icons.water_drop_outlined),
  bag('bag', 'Bag', Icons.backpack_outlined),
  book('book', 'Book', Icons.menu_book_outlined),
  headphones('headphones', 'Headphones', Icons.headphones_outlined),
  clothing('clothing', 'Clothing', Icons.checkroom_outlined),
  other('other', 'Other', Icons.category_outlined);

  const ItemCategory(this.value, this.label, this.icon);

  final String value;
  final String label;
  final IconData icon;

  static ItemCategory fromValue(String? raw) {
    if (raw == null) return ItemCategory.other;
    for (final cat in ItemCategory.values) {
      if (cat.value == raw) return cat;
    }
    return ItemCategory.other;
  }
}
