import 'package:flutter_test/flutter_test.dart';
import 'package:packagebuddy/screens/add.dart';

void main() {
  test('extractTrackingNumber requires digits and avoids English words', () {
    expect(
      extractTrackingNumber('Your CONFIRMATION for order is 1Z999AA10123456784 thanks!'),
      '1Z999AA10123456784',
    );
    expect(
      extractTrackingNumber('SHIPPINGINFORMATION 9400111899223344556677'),
      '9400111899223344556677',
    );
  });

  test('extractTrackingNumber parses common carrier tracking URL query params', () {
    expect(
      extractTrackingNumber('Track it here: https://tools.usps.com/go/TrackConfirmAction?tLabels=9400111899223344556677.'),
      '9400111899223344556677',
    );
    expect(
      extractTrackingNumber('https://www.ups.com/track?tracknum=1Z999AA10123456784&loc=en_US'),
      '1Z999AA10123456784',
    );
    expect(
      extractTrackingNumber('https://www.fedex.com/fedextrack/?trknbr=123456789012'),
      '123456789012',
    );
  });

  test('extractTrackingNumber accepts plain tracking numbers directly', () {
    expect(extractTrackingNumber('  TBA123456789012  '), 'TBA123456789012');
  });
}
