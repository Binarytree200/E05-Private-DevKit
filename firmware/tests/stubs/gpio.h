static unsigned mock_gpio=3;
#define IO_PORTC_10 0
#define IO_PORTC_11 1
static int gpio_read(unsigned pin){return (mock_gpio>>pin)&1;}
